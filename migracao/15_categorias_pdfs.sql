-- ============================================================================
-- Enxoval do Aprovado — categorias com ordem (Online e Bizus) + PDFs dos bizus
-- Rode no SQL Editor DEPOIS do 14_virada.sql. Reexecutável.
--
-- categorias: nome + ordem. tipo 'online' = catálogo inteiro (concurso_id vazio);
--             tipo 'bizu' = por concurso. Produtos e bizus continuam guardando o NOME da
--             categoria (texto); esta tabela dá a ORDEM e permite categoria vazia.
--   * renomear  → muda o nome aqui e em todos os produtos/bizus dela (mesmo escopo);
--   * excluir   → só categoria vazia (senão avisa quantos produtos/bizus ainda tem);
--   * ordenar   → admin_ordenar_categorias(lista de ids na ordem nova);
--   * salvar um produto/bizu com categoria nova cria a categoria no fim (_garante_categoria).
-- PDFs: bucket público "bizus" (só PDF, até 20 MB); só a equipe que pode editar envia/apaga.
-- ============================================================================

create table if not exists categorias (
  id          uuid primary key default gen_random_uuid(),
  tipo        text not null check (tipo in ('online', 'bizu')),
  concurso_id uuid references concursos(id) on delete cascade,
  nome        text not null check (btrim(nome) <> ''),
  ordem       int  not null default 0,
  created_at  timestamptz not null default now(),
  check ((tipo = 'online') = (concurso_id is null)),
  unique nulls not distinct (tipo, concurso_id, nome)
);
create index if not exists idx_categorias_ordem on categorias (tipo, concurso_id, ordem);

alter table categorias enable row level security;
revoke all on categorias from anon, authenticated;
grant select on categorias to anon, authenticated;
grant all on categorias to service_role;
drop policy if exists leitura_publica on categorias;
create policy leitura_publica on categorias for select to anon, authenticated using (true);

drop trigger if exists trg_alteracao on categorias;
create trigger trg_alteracao after insert or update or delete on categorias
  for each row execute function registrar_alteracao();

-- primeira carga = a ordem que o site mostra hoje
--   online: alfabética (o site ordenava por categoria); bizus: ordem do 1º bizu de cada categoria
insert into categorias (tipo, concurso_id, nome, ordem)
select 'online', null, categoria, row_number() over (order by categoria)
  from (select distinct btrim(categoria) categoria from produtos_online where btrim(coalesce(categoria, '')) <> '') x
on conflict do nothing;
insert into categorias (tipo, concurso_id, nome, ordem)
select 'bizu', concurso_id, categoria, row_number() over (partition by concurso_id order by min_ordem, categoria)
  from (select concurso_id, btrim(categoria) categoria, min(ordem) min_ordem from bizus
         where btrim(coalesce(categoria, '')) <> '' group by concurso_id, btrim(categoria)) x
on conflict do nothing;

-- ---------------------------------------------------------------- funções
-- cria a categoria (no fim) se ainda não existe; usada ao salvar produto/bizu
create or replace function _garante_categoria(p_tipo text, p_conc uuid, p_nome text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if btrim(coalesce(p_nome, '')) = '' then return; end if;
  insert into categorias (tipo, concurso_id, nome, ordem)
  values (p_tipo, case when p_tipo = 'bizu' then p_conc end, btrim(p_nome),
          coalesce((select max(ordem) from categorias where tipo = p_tipo and concurso_id is not distinct from
                    case when p_tipo = 'bizu' then p_conc end), 0) + 1)
  on conflict do nothing;
end $$;
revoke execute on function _garante_categoria(text, uuid, text) from public, anon, authenticated;

-- criar (sem id) ou renomear (com id). p = {id?, tipo, concurso_id?, nome}
create or replace function admin_salvar_categoria(p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare
  v_id uuid := nullif(p ->> 'id', '')::uuid;
  v_nome text := _txt(p, 'nome');
  c categorias;
  v_tipo text; v_conc uuid;
begin
  perform _exige_edicao();
  if v_nome is null then perform _erro('Informe o nome da categoria.'); end if;
  if v_id is null then
    v_tipo := p ->> 'tipo'; v_conc := nullif(p ->> 'concurso_id', '')::uuid;
    if v_tipo not in ('online', 'bizu') then perform _erro('Tipo de categoria inválido.'); end if;
    if v_tipo = 'bizu' and (v_conc is null or not exists (select 1 from concursos where id = v_conc)) then
      perform _erro('Escolha o concurso da categoria.');
    end if;
    if v_tipo = 'online' then v_conc := null; end if;
    if exists (select 1 from categorias where tipo = v_tipo and concurso_id is not distinct from v_conc and nome = v_nome) then
      perform _erro('Já existe uma categoria com esse nome.');
    end if;
    insert into categorias (tipo, concurso_id, nome, ordem)
    values (v_tipo, v_conc, v_nome,
            coalesce((select max(ordem) from categorias where tipo = v_tipo and concurso_id is not distinct from v_conc), 0) + 1)
    returning id into v_id;
    return v_id;
  end if;
  select * into c from categorias where id = v_id;
  if not found then perform _erro('Categoria não encontrada.'); end if;
  if c.nome = v_nome then return v_id; end if;
  if exists (select 1 from categorias where tipo = c.tipo and concurso_id is not distinct from c.concurso_id and nome = v_nome) then
    perform _erro('Já existe uma categoria com esse nome.');
  end if;
  update categorias set nome = v_nome where id = v_id;
  -- produtos/bizus da categoria levam o nome novo
  if c.tipo = 'online' then
    update produtos_online set categoria = v_nome where btrim(categoria) = c.nome;
  else
    update bizus set categoria = v_nome where concurso_id = c.concurso_id and btrim(categoria) = c.nome;
  end if;
  return v_id;
end $$;

create or replace function admin_excluir_categoria(p_id uuid) returns text
language plpgsql security definer set search_path = public as $$
declare c categorias; n int;
begin
  perform _exige_edicao();
  select * into c from categorias where id = p_id;
  if not found then perform _erro('Categoria não encontrada.'); end if;
  if c.tipo = 'online' then
    select count(*) into n from produtos_online where btrim(categoria) = c.nome;
    if n > 0 then perform _erro(format('A categoria tem %s produto(s): mova ou exclua os produtos antes.', n)); end if;
  else
    select count(*) into n from bizus where concurso_id = c.concurso_id and btrim(categoria) = c.nome;
    if n > 0 then perform _erro(format('A categoria tem %s bizu(s): mova ou exclua os bizus antes.', n)); end if;
  end if;
  delete from categorias where id = p_id;
  return 'removido';
end $$;

-- nova ordem: lista completa dos ids do mesmo escopo (tipo + concurso), na ordem desejada
create or replace function admin_ordenar_categorias(p_ids uuid[]) returns int
language plpgsql security definer set search_path = public as $$
declare v_tipo text; v_conc uuid; n int;
begin
  perform _exige_edicao();
  if coalesce(array_length(p_ids, 1), 0) = 0 then perform _erro('Lista de categorias vazia.'); end if;
  select tipo, concurso_id into v_tipo, v_conc from categorias where id = p_ids[1];
  if not found then perform _erro('Categoria não encontrada.'); end if;
  if (select count(*) from categorias where id = any(p_ids) and tipo = v_tipo and concurso_id is not distinct from v_conc)
     <> array_length(p_ids, 1)
     or (select count(*) from categorias where tipo = v_tipo and concurso_id is not distinct from v_conc) <> array_length(p_ids, 1) then
    perform _erro('A lista precisa ter todas as categorias do mesmo grupo, uma vez cada.');
  end if;
  update categorias c set ordem = x.pos from unnest(p_ids) with ordinality x(id, pos) where c.id = x.id and c.ordem is distinct from x.pos;
  get diagnostics n = row_count;
  return n;
end $$;

do $$
declare f text;
begin
  foreach f in array array['admin_salvar_categoria(jsonb)', 'admin_excluir_categoria(uuid)', 'admin_ordenar_categorias(uuid[])'] loop
    execute format('revoke execute on function %s from public, anon', f);
    execute format('grant execute on function %s to authenticated', f);
  end loop;
end $$;

-- salvar produto/bizu com categoria nova → a categoria passa a existir (no fim da ordem)
create or replace function _categoria_produto() returns trigger
language plpgsql security definer set search_path = public as $$
begin perform _garante_categoria('online', null, new.categoria); return null; end $$;
drop trigger if exists trg_categoria on produtos_online;
create trigger trg_categoria after insert or update of categoria on produtos_online
  for each row execute function _categoria_produto();

create or replace function _categoria_bizu() returns trigger
language plpgsql security definer set search_path = public as $$
begin perform _garante_categoria('bizu', new.concurso_id, new.categoria); return null; end $$;
drop trigger if exists trg_categoria on bizus;
create trigger trg_categoria after insert or update of categoria, concurso_id on bizus
  for each row execute function _categoria_bizu();

-- ---------------------------------------------------------------- PDFs dos bizus (Storage)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('bizus', 'bizus', true, 20971520, array['application/pdf'])
on conflict (id) do update set public = true, file_size_limit = 20971520, allowed_mime_types = array['application/pdf'];

-- quem pode enviar/apagar: equipe com edição (proprietário/admin) e painel liberado
create or replace function pode_enviar_arquivo() returns boolean
language sql stable security definer set search_path = public as $$
  select pode_editar() and _painel_liberado()
$$;
revoke execute on function pode_enviar_arquivo() from public, anon;
grant execute on function pode_enviar_arquivo() to authenticated;

drop policy if exists bizus_enviar on storage.objects;
create policy bizus_enviar on storage.objects for insert to authenticated
  with check (bucket_id = 'bizus' and public.pode_enviar_arquivo());
-- apagar pela API exige também ler o registro do arquivo (a leitura pública do PDF não depende disto)
drop policy if exists bizus_ler on storage.objects;
create policy bizus_ler on storage.objects for select to authenticated
  using (bucket_id = 'bizus' and public.pode_enviar_arquivo());
drop policy if exists bizus_apagar on storage.objects;
create policy bizus_apagar on storage.objects for delete to authenticated
  using (bucket_id = 'bizus' and public.pode_enviar_arquivo());

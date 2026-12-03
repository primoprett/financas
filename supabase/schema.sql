-- Finanças Primo e Cacau: banco de dados.
-- No Supabase: SQL Editor → New query → cole este arquivo inteiro → Run.
-- Pode rodar de novo sem problema: nada é apagado.

create extension if not exists pgcrypto;

-- A "casa" que vocês dois compartilham
create table if not exists public.households (
  id uuid primary key default gen_random_uuid(),
  code text not null unique default upper(substr(encode(gen_random_bytes(6), 'hex'), 1, 6)),
  created_at timestamptz not null default now()
);

-- Quem mora na casa (cada login) e a chave do Atalho do Apple Pay de cada um
create table if not exists public.members (
  user_id uuid primary key references auth.users(id) on delete cascade,
  household_id uuid not null references public.households(id) on delete cascade,
  who text not null check (who in ('primo', 'cacau')),
  token text not null unique default encode(gen_random_bytes(18), 'hex'),
  unique (household_id, who)
);

-- Tudo do app: lançamentos, contas a pagar, orçamentos, metas, investimentos, contas bancárias
create table if not exists public.items (
  household_id uuid not null references public.households(id) on delete cascade,
  id text not null,
  kind text not null,
  data jsonb not null,
  updated_at timestamptz not null default now(),
  updated_by uuid default auth.uid(),
  primary key (household_id, id)
);
create index if not exists items_kind on public.items (household_id, kind);

create or replace function public.touch() returns trigger language plpgsql as $$
begin new.updated_at = now(); new.updated_by = coalesce(auth.uid(), new.updated_by); return new; end $$;
drop trigger if exists items_touch on public.items;
create trigger items_touch before update on public.items for each row execute function public.touch();

-- Segurança: cada pessoa só enxerga a própria casa
create or replace function public.my_household() returns uuid
language sql stable security definer set search_path = public as
$$ select household_id from public.members where user_id = auth.uid() $$;

alter table public.households enable row level security;
alter table public.members enable row level security;
alter table public.items enable row level security;

drop policy if exists hh_read on public.households;
create policy hh_read on public.households for select to authenticated using (id = public.my_household());
drop policy if exists mem_read on public.members;
create policy mem_read on public.members for select to authenticated using (household_id = public.my_household());
drop policy if exists items_all on public.items;
create policy items_all on public.items for all to authenticated
  using (household_id = public.my_household()) with check (household_id = public.my_household());

-- Criar a casa (o primeiro a entrar)
create or replace function public.create_household(p_who text) returns public.members
language plpgsql security definer set search_path = public as $$
declare h uuid; m public.members;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro'; end if;
  if exists (select 1 from members where user_id = auth.uid()) then raise exception 'Você já está em uma casa'; end if;
  insert into households default values returning id into h;
  insert into members (user_id, household_id, who) values (auth.uid(), h, p_who) returning * into m;
  return m;
end $$;

-- Entrar na casa com o código (o segundo a entrar)
create or replace function public.join_household(p_code text, p_who text) returns public.members
language plpgsql security definer set search_path = public as $$
declare h uuid; m public.members;
begin
  if auth.uid() is null then raise exception 'Faça login primeiro'; end if;
  if exists (select 1 from members where user_id = auth.uid()) then raise exception 'Você já está em uma casa'; end if;
  select id into h from households where code = upper(trim(p_code));
  if h is null then raise exception 'Código não encontrado'; end if;
  if exists (select 1 from members where household_id = h and who = p_who) then
    raise exception 'Esse nome já está em uso nesta casa: escolha o outro';
  end if;
  insert into members (user_id, household_id, who) values (auth.uid(), h, p_who) returning * into m;
  return m;
end $$;

-- Usado pelo Atalho do iPhone quando vocês pagam com Apple Pay.
-- Sem categoria, o gasto entra como "A classificar" e aparece no topo do Início.
create or replace function public.apple_pay(
  p_token text, p_valor text, p_local text default '', p_cartao text default '', p_categoria text default null
) returns text
language plpgsql security definer set search_path = public as $$
declare m public.members; s text; v numeric; acc text; cat text; new_id text;
begin
  select * into m from members where token = p_token;
  if m.user_id is null then raise exception 'Chave do Atalho inválida'; end if;

  s := regexp_replace(coalesce(p_valor, ''), '[^0-9,.-]', '', 'g');
  if position(',' in s) > 0 then s := replace(replace(s, '.', ''), ',', '.'); end if;
  if s = '' then raise exception 'Valor vazio'; end if;
  v := abs(s::numeric);

  select data->>'id' into acc from items
   where household_id = m.household_id and kind = 'acc' and coalesce(p_cartao, '') <> ''
     and (p_cartao ilike '%' || (data->>'s') || '%' or p_cartao ilike '%' || (data->>'n') || '%')
   order by (data->>'o' = m.who) desc limit 1;
  if acc is null then
    select data->>'id' into acc from items
     where household_id = m.household_id and kind = 'acc'
     order by (data->>'o' = m.who) desc limit 1;
  end if;

  cat := nullif(trim(coalesce(p_categoria, '')), '');
  if cat in ('Depois', 'Classificar depois') then cat := null; end if;
  new_id := 'ap-' || gen_random_uuid();

  insert into items (household_id, id, kind, data, updated_by) values (
    m.household_id, new_id, 'tx',
    jsonb_build_object(
      'id', new_id,
      'd', to_char(now() at time zone 'America/Sao_Paulo', 'YYYY-MM-DD'),
      'n', coalesce(nullif(trim(p_local), ''), 'Apple Pay'),
      'c', coalesce(cat, 'A classificar'),
      'v', -v,
      'a', acc,
      'p', 'casa',
      'u', 1,
      'by', m.who,
      'pend', cat is null,
      'ts', (extract(epoch from now()) * 1000)::bigint
    ),
    m.user_id
  );
  return 'Lançado R$ ' || replace(to_char(v, 'FM999999990.00'), '.', ',') || coalesce(' em ' || cat, ' (classifique no app)');
end $$;

revoke all on function public.apple_pay(text, text, text, text, text) from public;
grant execute on function public.apple_pay(text, text, text, text, text) to anon, authenticated;
revoke all on function public.create_household(text) from public, anon;
grant execute on function public.create_household(text) to authenticated;
revoke all on function public.join_household(text, text) from public, anon;
grant execute on function public.join_household(text, text) to authenticated;

-- Permissões das tabelas (a segurança fina fica nas regras acima)
grant usage on schema public to anon, authenticated;
grant select on public.households, public.members to authenticated;
grant select, insert, update, delete on public.items to authenticated;

-- Tempo real: quando um lança, o celular do outro atualiza sozinho
do $$ begin
  alter publication supabase_realtime add table public.items;
exception when duplicate_object then null; when undefined_object then null;
end $$;

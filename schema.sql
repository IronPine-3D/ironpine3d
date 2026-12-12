-- Iron Pine order app: run once in Supabase > SQL Editor (safe to run again)

-- ===== Shop owner =====
-- After creating your own login (Authentication > Users > Add user), add yourself here:
--   insert into public.shop_admins (user_id) select id from auth.users where email = 'YOUR-EMAIL';
create table if not exists public.shop_admins (user_id uuid primary key references auth.users on delete cascade);
alter table public.shop_admins enable row level security;  -- no policies: nobody reads it through the site
create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.shop_admins where user_id = auth.uid());
$$;
grant execute on function public.is_admin() to anon, authenticated;

-- ===== Customer accounts =====
create table if not exists public.customers (
  id uuid primary key references auth.users on delete cascade,
  name text, email text, phone text,
  created_at timestamptz not null default now()
);
alter table public.customers enable row level security;
drop policy if exists "customer reads self" on public.customers;
create policy "customer reads self" on public.customers for select to authenticated
  using (id = auth.uid() or public.is_admin());
drop policy if exists "customer updates self" on public.customers;
create policy "customer updates self" on public.customers for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
-- Create the customer row automatically when someone signs up
create or replace function public.new_customer() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.customers (id, name, email, phone)
  values (new.id, new.raw_user_meta_data->>'name', new.email, new.raw_user_meta_data->>'phone')
  on conflict (id) do nothing;
  return new;
end $$;
drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.new_customer();

-- ===== Orders =====
create table if not exists public.orders (
  id text primary key,
  type text not null,
  status text not null default 'New',
  printer text default 'No printer yet',
  created bigint not null,
  fields jsonb not null,
  files text[] default '{}',
  token text,             -- secret in the customer's order link
  quote numeric,          -- quoted total in dollars
  pay_url text,           -- Stripe Payment Link or invoice URL
  pay_note text,          -- Full payment / 50% deposit / Remaining balance
  customer_id uuid references auth.users on delete set null
);
alter table public.orders add column if not exists token text;
alter table public.orders add column if not exists quote numeric;
alter table public.orders add column if not exists pay_url text;
alter table public.orders add column if not exists pay_note text;
alter table public.orders add column if not exists customer_id uuid references auth.users on delete set null;
alter table public.orders enable row level security;

-- Anyone (guest or logged-in customer) may add an order, always New with no quote.
-- A logged-in customer can only attach an order to their own account.
drop policy if exists "customers add orders" on public.orders;
create policy "customers add orders" on public.orders for insert to anon, authenticated
  with check (status = 'New' and quote is null and pay_url is null and length(token) >= 20
              and (customer_id is null or customer_id = auth.uid()));
-- Only the shop sees and edits the whole queue. Customers see theirs through my_orders() below.
drop policy if exists "shop reads" on public.orders;
create policy "shop reads" on public.orders for select to authenticated using (public.is_admin());
drop policy if exists "shop updates" on public.orders;
create policy "shop updates" on public.orders for update to authenticated using (public.is_admin());

-- Place in the print line: paid jobs (Paid or Sliced), counting only how many paid jobs came earlier.
create or replace function public.queue_pos(p_status text, p_created bigint) returns int
language sql stable security definer set search_path = public as $$
  select case when p_status in ('Paid','Sliced') then
    (select count(*)::int + 1 from public.orders x
      where x.status in ('Paid','Sliced','Printing') and x.created < p_created) end;
$$;
revoke all on function public.queue_pos(text, bigint) from public, anon, authenticated;

-- Customer order page (secret link): only status and payment info for that one order
drop function if exists public.order_status(text, text);
create function public.order_status(p_id text, p_token text)
returns table (id text, type text, status text, created bigint, quote numeric, pay_url text, pay_note text, queue_pos int)
language sql stable security definer set search_path = public as $$
  select o.id, o.type, o.status, o.created, o.quote, o.pay_url, o.pay_note, public.queue_pos(o.status, o.created)
  from public.orders o
  where o.id = p_id and o.token is not null and o.token = p_token;
$$;
revoke all on function public.order_status(text, text) from public;
grant execute on function public.order_status(text, text) to anon, authenticated;

-- Logged-in customer's own orders, newest first
drop function if exists public.my_orders();
create function public.my_orders()
returns table (id text, type text, status text, created bigint, quote numeric, pay_url text, pay_note text, queue_pos int)
language sql stable security definer set search_path = public as $$
  select o.id, o.type, o.status, o.created, o.quote, o.pay_url, o.pay_note, public.queue_pos(o.status, o.created)
  from public.orders o
  where auth.uid() is not null and o.customer_id = auth.uid()
  order by o.created desc;
$$;
revoke all on function public.my_orders() from public, anon;
grant execute on function public.my_orders() to authenticated;

-- ===== File uploads (STL, 3MF, STEP, photos), private, 50 MB each =====
insert into storage.buckets (id, name, public, file_size_limit)
values ('uploads','uploads', false, 52428800) on conflict do nothing;
drop policy if exists "customers upload" on storage.objects;
create policy "customers upload" on storage.objects for insert to anon, authenticated
  with check (bucket_id = 'uploads');
drop policy if exists "shop downloads" on storage.objects;
create policy "shop downloads" on storage.objects for select to authenticated
  using (bucket_id = 'uploads' and public.is_admin());

-- Live updates for the print queue (an "already member" error on a re-run is fine)
alter publication supabase_realtime add table public.orders;

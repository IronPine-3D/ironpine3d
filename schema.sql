-- Iron Pine order app: run once in Supabase > SQL Editor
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
  pay_note text           -- Full payment / 50% deposit / Remaining balance
);
-- Safe to re-run on an older table
alter table public.orders add column if not exists token text;
alter table public.orders add column if not exists quote numeric;
alter table public.orders add column if not exists pay_url text;
alter table public.orders add column if not exists pay_note text;

alter table public.orders enable row level security;
-- Customers (not logged in) may only add orders, always starting as New with no quote
drop policy if exists "customers add orders" on public.orders;
create policy "customers add orders" on public.orders for insert to anon
  with check (status = 'New' and quote is null and pay_url is null and length(token) >= 20);
-- Only the logged-in shop owner can read and update the queue
drop policy if exists "shop reads" on public.orders;
create policy "shop reads" on public.orders for select to authenticated using (true);
drop policy if exists "shop updates" on public.orders;
create policy "shop updates" on public.orders for update to authenticated using (true);

-- Customer order page: returns only status and payment info, and only with the secret link
-- queue_pos: place in the print line for paid jobs waiting to print (Paid or Sliced).
-- Counts only how many paid jobs were ordered earlier; never returns other orders' details.
drop function if exists public.order_status(text, text);
create function public.order_status(p_id text, p_token text)
returns table (id text, type text, status text, quote numeric, pay_url text, pay_note text, queue_pos int)
language sql stable security definer set search_path = public as $$
  select o.id, o.type, o.status, o.quote, o.pay_url, o.pay_note,
    case when o.status in ('Paid','Sliced') then
      (select count(*)::int + 1 from public.orders x
        where x.status in ('Paid','Sliced','Printing') and x.created < o.created)
    end
  from public.orders o
  where o.id = p_id and o.token is not null and o.token = p_token;
$$;
revoke all on function public.order_status(text, text) from public;
grant execute on function public.order_status(text, text) to anon, authenticated;

-- Private bucket for customer uploads (STL, 3MF, STEP, photos), 50 MB each
insert into storage.buckets (id, name, public, file_size_limit)
values ('uploads','uploads', false, 52428800) on conflict do nothing;
drop policy if exists "customers upload" on storage.objects;
create policy "customers upload" on storage.objects for insert to anon
  with check (bucket_id = 'uploads');
drop policy if exists "shop downloads" on storage.objects;
create policy "shop downloads" on storage.objects for select to authenticated
  using (bucket_id = 'uploads');
-- Live updates for the print queue (ignore an "already member" error on re-run)
alter publication supabase_realtime add table public.orders;

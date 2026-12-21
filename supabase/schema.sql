-- =====================================================================
--  السلطان للتوزيع - نظام مديونيات المناديب
--  Supabase / Postgres schema. Run once in: Supabase > SQL Editor.
--
--  Principles:
--   * Money records (transactions) are append-only. Nobody can DELETE,
--     and the only UPDATE allowed is an admin approving/rejecting a
--     pending correction. History is permanent (audit / disputes).
--   * A rep sees and writes only his own customers and records (RLS).
--   * New credit (invoice) is refused in the database when it would
--     push the rep above his credit limit.
--   * Reps cannot backdate records (time is set by the server).
-- =====================================================================

create extension if not exists pgcrypto;

-- ---------------------------------------------------------------------
-- Profiles (one per login)
-- ---------------------------------------------------------------------
create table if not exists public.profiles (
  id            uuid primary key references auth.users(id) on delete restrict,
  username      text not null unique,
  full_name     text not null,
  role          text not null default 'rep' check (role in ('rep','admin')),
  credit_limit  numeric(14,2) not null default 0 check (credit_limit >= 0),
  active        boolean not null default false,
  created_at    timestamptz not null default now()
);
-- Agencies / brands (توكيلات), e.g. Tiger, Molfix. Admin adds them; each rep belongs to one.
create table if not exists public.agencies (
  id          uuid primary key default gen_random_uuid(),
  name        text not null unique check (length(trim(name)) > 0),
  created_at  timestamptz not null default now()
);
alter table public.profiles add column if not exists agency_id uuid references public.agencies(id);

-- Each rep sells either retail (قطاعي) or wholesale (جملة) only; chosen at sign-up.
alter table public.profiles add column if not exists rep_type text
  check (rep_type in ('retail','wholesale'));

create or replace function public.is_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin' and active);
$$;

-- Two kinds of admin:
--   owner (Sayed, Mohamed): is_owner = true -> every agency; only owners set permissions.
--   manager: scopes = [{"agency_id": "...", "rep_type": "retail"|"wholesale"}, ...] set by an owner;
--            sees only reps (and their customers / ledger) whose agency + type is in the list.
alter table public.profiles add column if not exists is_owner boolean not null default false;
alter table public.profiles add column if not exists scopes jsonb not null default '[]'::jsonb;
-- job title shown in the app, e.g. مدير عام / مدير فرع تايجر / مشرف تجزئة / مشرف جملة (set by owners)
alter table public.profiles add column if not exists title text;
-- what a manager may do besides looking: 'credit' (change credit limits), 'review' (corrections and returns),
-- 'coding' (give new customers a code), 'cash' (cash office: receive the reps' closings). Owners can do all of it.
alter table public.profiles add column if not exists perms jsonb not null default '[]'::jsonb;

create or replace function public.is_owner() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.profiles where id = auth.uid() and role = 'admin' and active and is_owner);
$$;

create or replace function public.has_perm(p text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_owner() or exists (select 1 from public.profiles where id = auth.uid() and role = 'admin' and active and perms ? p);
$$;

-- Is (agency, type) inside the current admin's scopes?
create or replace function public.in_my_scopes(p_agency uuid, p_type text) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from public.profiles me, jsonb_array_elements(me.scopes) e
    where me.id = auth.uid() and me.role = 'admin' and me.active
      and e->>'agency_id' = p_agency::text and e->>'rep_type' = p_type);
$$;

-- Can the current admin see / manage this rep (and the rep's customers and ledger)?
create or replace function public.can_manage_rep(rid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.is_owner() or exists (
    select 1 from public.profiles r
    where r.id = rid and r.role = 'rep' and public.in_my_scopes(r.agency_id, r.rep_type));
$$;


-- New sign-up -> inactive rep profile (admin activates + sets limit)
create or replace function public.handle_new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into public.profiles (id, username, full_name, rep_type, agency_id)
  values (
    new.id,
    lower(coalesce(new.raw_user_meta_data->>'username', split_part(new.email, '@', 1))),
    coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), split_part(new.email, '@', 1)),
    case when new.raw_user_meta_data->>'rep_type' in ('retail','wholesale') then new.raw_user_meta_data->>'rep_type' end,
    (select a.id from public.agencies a where a.id::text = new.raw_user_meta_data->>'agency_id')
  );
  return new;
end $$;

drop trigger if exists on_auth_user_created on auth.users;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- Only admins may change role / limit / active; keep an audit trail.
create table if not exists public.audit_log (
  id          bigserial primary key,
  at          timestamptz not null default now(),
  actor       uuid default auth.uid(),
  entity      text not null,
  entity_id   text not null,
  action      text not null,
  details     jsonb
);

create or replace function public.guard_profile_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.id <> old.id or new.username <> old.username then
    raise exception 'لا يمكن تغيير اسم المستخدم';
  end if;
  -- auth.uid() is null only for the SQL editor / service role (owner setup)
  if auth.uid() is not null and not public.is_admin() then
    raise exception 'التعديل مسموح للإدارة فقط';
  end if;
  if new.is_owner is distinct from old.is_owner and auth.uid() is not null then
    raise exception 'مينفعش تغيير المدير العام من هنا';
  end if;
  if auth.uid() is not null and public.is_owner() then
    if old.is_owner and old.id <> auth.uid() then raise exception 'مينفعش تعدّل حساب مدير عام تاني'; end if;
  elsif auth.uid() is not null then
    -- managers: only reps inside their scopes, never permissions, never move a rep outside their scopes
    if not public.can_manage_rep(old.id) then raise exception 'الحساب ده مش في صلاحياتك'; end if;
    if new.role <> old.role or new.scopes is distinct from old.scopes or new.title is distinct from old.title or new.perms is distinct from old.perms or new.premium is distinct from old.premium or new.no_photo is distinct from old.no_photo then raise exception 'الصلاحيات بيحددها المدير العام بس'; end if;
    if not public.in_my_scopes(new.agency_id, new.rep_type) then raise exception 'مينفعش تنقل مندوب لحاجة مش في صلاحياتك'; end if;
    -- rep type / agency / stopping an account: owners and the accountant ('credit') only; supervisors just view
    if not public.has_perm('credit') and (new.rep_type is distinct from old.rep_type or new.agency_id is distinct from old.agency_id or new.active is distinct from old.active) then raise exception 'التعديل ده للمحاسب والمدير العام بس'; end if;
  end if;
  -- credit limits: only owners and whoever has the 'credit' permission (the branch accountant)
  if auth.uid() is not null and new.credit_limit is distinct from old.credit_limit and not public.has_perm('credit') then
    raise exception 'تعديل حد الائتمان للمحاسب والمدير العام بس';
  end if;
  insert into public.audit_log (entity, entity_id, action, details)
  values ('profile', old.id::text, 'update', jsonb_build_object(
    'before', jsonb_build_object('role', old.role, 'credit_limit', old.credit_limit, 'active', old.active, 'full_name', old.full_name, 'rep_type', old.rep_type, 'agency_id', old.agency_id, 'scopes', old.scopes),
    'after',  jsonb_build_object('role', new.role, 'credit_limit', new.credit_limit, 'active', new.active, 'full_name', new.full_name, 'rep_type', new.rep_type, 'agency_id', new.agency_id, 'scopes', new.scopes)));
  return new;
end $$;

drop trigger if exists profiles_guard on public.profiles;
create trigger profiles_guard before update on public.profiles
  for each row execute function public.guard_profile_update();

-- ---------------------------------------------------------------------
-- Customers (shops / kiosks). Traders have no login.
-- ---------------------------------------------------------------------
create table if not exists public.customers (
  id          uuid primary key default gen_random_uuid(),
  rep_id      uuid not null references public.profiles(id),
  name        text not null check (length(trim(name)) > 0),
  phone       text,
  location    text,
  debt_type   text not null default 'retail' check (debt_type in ('retail','wholesale')),
  created_at  timestamptz not null default now(),
  created_by  uuid default auth.uid() references public.profiles(id)
);
create index if not exists customers_rep_idx on public.customers(rep_id);
alter table public.customers add column if not exists agency_id uuid references public.agencies(id);
-- shop name is "name"; the person who owns it is owner_name
alter table public.customers add column if not exists owner_name text;
alter table public.customers add column if not exists photo text; -- path of the shop photo in storage bucket shop-photos
-- a rep's new customer is a coding request (pending) until someone with the 'coding' permission gives it a code
alter table public.customers add column if not exists code text;
alter table public.customers add column if not exists status text not null default 'approved' check (status in ('pending','approved','rejected','deleted'));
-- a deleted trader (حذف تاجر) is hidden with his history, never erased
alter table public.customers drop constraint if exists customers_status_check;
alter table public.customers add constraint customers_status_check check (status in ('pending','approved','rejected','deleted','moved'));
-- نقل العملاء: a moved trader keeps his history; the new rep gets a fresh record that points back to it
alter table public.customers add column if not exists moved_from uuid references public.customers(id);
alter table public.customers add column if not exists moved_to uuid references public.customers(id);
alter table public.customers add column if not exists deleted_by uuid references public.profiles(id);
alter table public.customers add column if not exists deleted_at timestamptz;
alter table public.customers add column if not exists opening_amount numeric(14,2) not null default 0 check (opening_amount >= 0);
alter table public.customers add column if not exists opening_date timestamptz;
alter table public.customers add column if not exists reviewed_by uuid references public.profiles(id);
alter table public.customers add column if not exists reviewed_at timestamptz;
create unique index if not exists customers_code_key on public.customers(code) where code is not null;

create or replace function public.next_customer_code() returns text
language sql volatile security definer set search_path = public as $$
  select (greatest(1000, coalesce(max(code::bigint), 0)) + 1)::text from public.customers where code ~ '^[0-9]{1,15}$';
$$;

create or replace function public.guard_customer_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare me public.profiles;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null or not me.active then raise exception 'الحساب غير مفعل'; end if;
  if current_setting('alsultan.moving', true) = 'on' then -- transfer_customers already checked everything
    new.created_by := me.id; new.created_at := now(); return new;
  end if;
  if me.role <> 'admin' then
    new.rep_id := me.id;
  elsif not public.can_manage_rep(new.rep_id) then
    raise exception 'المندوب ده مش في توكيلك';
  end if;
  -- the customer's type always follows the rep who owns it
  new.debt_type := coalesce((select rep_type from public.profiles where id = new.rep_id), 'retail');
  new.agency_id := (select agency_id from public.profiles where id = new.rep_id);
  new.created_by := me.id;
  new.created_at := now();
  new.opening_amount := greatest(coalesce(new.opening_amount, 0), 0);
  new.reviewed_by := null; new.reviewed_at := null;
  if (me.role = 'admin' and public.has_perm('coding')) or not public.setting_on('coding_required') then
    new.status := 'approved';
    new.code := coalesce(nullif(trim(new.code), ''), public.next_customer_code());
  else
    new.status := 'pending';
    new.code := null;
  end if;
  return new;
end $$;

drop trigger if exists customers_guard_ins on public.customers;
create trigger customers_guard_ins before insert on public.customers
  for each row execute function public.guard_customer_insert();

create or replace function public.guard_customer_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() then raise exception 'تعديل بيانات العميل للإدارة فقط'; end if;
  if current_setting('alsultan.moving', true) = 'on' then
    insert into public.audit_log (entity, entity_id, action, details)
    values ('customer', old.id::text, 'move', jsonb_build_object('before', to_jsonb(old), 'after', to_jsonb(new)));
    return new;
  end if;
  if old.status = 'moved' then raise exception 'العميل ده اتنقل لمندوب تاني'; end if;
  if not public.can_manage_rep(old.rep_id) or not public.can_manage_rep(new.rep_id) then
    raise exception 'العميل ده مش في توكيلك';
  end if;
  new.debt_type := coalesce((select rep_type from public.profiles where id = new.rep_id), old.debt_type);
  new.agency_id := (select agency_id from public.profiles where id = new.rep_id);
  if old.status = 'deleted' then raise exception 'العميل ده اتحذف';
  elsif new.status = 'deleted' then
    if not public.is_owner() then raise exception 'حذف التاجر للمدير العام بس'; end if;
    new.deleted_by := auth.uid(); new.deleted_at := now();
  elsif (new.status, new.code) is distinct from (old.status, old.code) then
    if not public.has_perm('coding') then raise exception 'تكويد العملاء محتاج صلاحية'; end if;
    if old.status <> 'pending' and new.status is distinct from old.status then raise exception 'الطلب ده اتراجع قبل كده'; end if;
    if new.status = 'approved' and coalesce(trim(new.code), '') = '' then raise exception 'اكتب كود العميل'; end if;
  end if;
  if new.opening_amount is distinct from old.opening_amount or new.opening_date is distinct from old.opening_date then
    raise exception 'الرصيد الافتتاحي لا يعدل';
  end if;
  -- the trader's details (shop, owner, phone, address): owners only (DR 2026-12-17)
  if (new.name, new.owner_name, new.phone, new.location) is distinct from (old.name, old.owner_name, old.phone, old.location) and not public.is_owner() then
    raise exception 'تعديل بيانات التاجر للمدير العام بس';
  end if;
  insert into public.audit_log (entity, entity_id, action, details)
  values ('customer', old.id::text, 'update', jsonb_build_object('before', to_jsonb(old), 'after', to_jsonb(new)));
  return new;
end $$;

drop trigger if exists customers_guard_upd on public.customers;
create trigger customers_guard_upd before update on public.customers
  for each row execute function public.guard_customer_update();

create or replace function public.cairo_today() returns date
language sql stable as $$ select (now() at time zone 'Africa/Cairo')::date $$;

-- Daily closing: no fixed hours. The rep's day stays open until he closes it and a new one starts right after.
-- day = the date of the first entry in that closing; توريد = the collections.
create table if not exists public.day_closings (
  id           uuid primary key default gen_random_uuid(),
  rep_id       uuid not null default auth.uid() references public.profiles(id),
  day          date not null default public.cairo_today(),
  collections  numeric(14,2) not null default 0,
  invoices     numeric(14,2) not null default 0,
  returns      numeric(14,2) not null default 0,
  remitted     numeric(14,2) not null default 0 check (remitted >= 0),
  note         text,
  created_at   timestamptz not null default now()
);
alter table public.day_closings drop constraint if exists day_closings_rep_id_day_key;
create index if not exists day_closings_rep_idx on public.day_closings(rep_id, created_at);

-- ---------------------------------------------------------------------
-- Transactions (append-only ledger)
--   opening    : opening balance when the customer is first added  (+)
--   invoice    : new sale on credit, due after 15 days              (+)
--   collection : money collected from the customer                  (-)
--   correction : signed amount; from a rep it waits for admin approval
-- ---------------------------------------------------------------------
create table if not exists public.transactions (
  id           uuid primary key default gen_random_uuid(),
  customer_id  uuid not null references public.customers(id),
  rep_id       uuid not null references public.profiles(id),
  kind         text not null,
  amount       numeric(14,2) not null check (amount <> 0),
  note         text,
  status       text not null default 'approved' check (status in ('approved','pending','rejected')),
  corrects_id  uuid references public.transactions(id),
  occurred_at  timestamptz not null default now(),
  created_at   timestamptz not null default now(),
  created_by   uuid default auth.uid() references public.profiles(id),
  reviewed_by  uuid references public.profiles(id),
  reviewed_at  timestamptz,
  constraint positive_unless_correction check (kind = 'correction' or amount > 0)
);
-- return = goods sent back: lowers the debt like a collection but is not counted as collection
alter table public.transactions drop constraint if exists transactions_kind_check;
alter table public.transactions add constraint transactions_kind_check check (kind in ('opening','invoice','collection','return','correction','transfer'));
-- transfer = debt moved with a trader to another rep (signed, like correction)
alter table public.transactions drop constraint if exists positive_unless_correction;
alter table public.transactions add constraint positive_unless_correction check (kind in ('correction','transfer') or amount > 0);
alter table public.transactions add column if not exists invoice_no text;
create index if not exists transactions_invoice_no_idx on public.transactions(invoice_no) where kind = 'invoice';
create index if not exists tx_customer_idx on public.transactions(customer_id, occurred_at);
create index if not exists tx_rep_idx on public.transactions(rep_id, occurred_at);

create or replace function public.customer_balance(cid uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when kind in ('collection','return') then -amount else amount end), 0)
  from public.transactions where customer_id = cid and status = 'approved';
$$;

create or replace function public.rep_balance(rid uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce(sum(case when kind in ('collection','return') then -amount else amount end), 0)
  from public.transactions t where t.rep_id = rid and t.status = 'approved'
    and not exists (select 1 from public.customers c where c.id = t.customer_id and c.status = 'deleted');
$$;

create or replace function public.guard_tx_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare
  me   public.profiles;
  cust public.customers;
  rep  public.profiles;
  bal  numeric;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null or not me.active then raise exception 'الحساب غير مفعل'; end if;

  select * into cust from public.customers where id = new.customer_id;
  if cust.id is null then raise exception 'العميل غير موجود'; end if;
  if me.role <> 'admin' and cust.rep_id <> me.id then raise exception 'العميل ده مش بتاعك'; end if;
  if me.role = 'admin' and not public.can_manage_rep(cust.rep_id) then raise exception 'العميل ده مش في توكيلك'; end if;
  if cust.status = 'deleted' then raise exception 'العميل ده اتحذف'; end if;
  if new.kind = 'transfer' and coalesce(current_setting('alsultan.moving', true), '') <> 'on' then raise exception 'نقل الرصيد من شاشة نقل العملاء بس'; end if;
  if cust.status = 'moved' then raise exception 'العميل ده اتنقل لمندوب تاني'; end if;
  if cust.status <> 'approved' then raise exception 'العميل ده لسه مستني التكويد'; end if;
  if me.role = 'admin' and new.kind in ('correction','return') and not public.has_perm('review') then
    raise exception 'التصحيح والمرتجعات محتاجين صلاحية';
  end if;
  if new.kind = 'invoice' then
    new.invoice_no := nullif(trim(coalesce(new.invoice_no, '')), '');
    if new.invoice_no is null and public.setting_on('invoice_no_required') then raise exception 'اكتب رقم الفاتورة'; end if;
    if new.invoice_no is null then -- no number to catch a double tap: same invoice from the same person within 15 seconds
      perform pg_advisory_xact_lock(hashtext('inv-nonum:' || new.customer_id::text));
      if exists (select 1 from public.transactions t where t.customer_id = new.customer_id and t.kind = 'invoice' and t.invoice_no is null
                 and t.amount = new.amount and t.created_by = auth.uid() and t.created_at > now() - interval '15 seconds') then
        raise exception 'الفاتورة دي اتسجلت خلاص';
      end if;
    end if;
  end if;
  if new.kind = 'invoice' and new.invoice_no is not null then
    -- the same invoice number can't be entered twice in one agency (double tap, or two reps typing the same paper)
    perform pg_advisory_xact_lock(hashtext('inv:' || coalesce((select agency_id::text from public.profiles where id = cust.rep_id), '') || ':' || new.invoice_no));
    if exists (select 1 from public.transactions t join public.profiles r on r.id = t.rep_id
               where t.kind = 'invoice' and t.invoice_no = new.invoice_no and t.status <> 'rejected'
                 and r.agency_id is not distinct from (select agency_id from public.profiles where id = cust.rep_id)) then
      raise exception 'رقم الفاتورة % متسجل قبل كده', new.invoice_no;
    end if;
  elsif new.kind <> 'invoice' then
    new.invoice_no := null;
  end if;

  new.rep_id     := cust.rep_id;
  new.created_by := me.id;
  new.created_at := now();
  new.reviewed_by := null;
  new.reviewed_at := null;

  if me.role <> 'admin' then
    -- reps cannot backdate, except the opening balance date (max 1 year back)
    if new.kind = 'opening' then
      new.occurred_at := least(greatest(coalesce(new.occurred_at, now()), now() - interval '365 days'), now());
    else
      new.occurred_at := now();
    end if;
    new.status := case when new.kind in ('correction','return') then 'pending' else 'approved' end;
  else
    new.status := 'approved';
    new.reviewed_by := case when new.kind in ('correction','return') then me.id end;
    new.reviewed_at := case when new.kind in ('correction','return') then now() end;
  end if;

  if new.kind = 'opening' and exists (select 1 from public.transactions where customer_id = new.customer_id and kind = 'opening') then
    raise exception 'الرصيد الافتتاحي متسجل قبل كده';
  end if;

  if new.kind in ('collection','return') then
    bal := public.customer_balance(new.customer_id);
    if new.amount > bal then
      raise exception 'المبلغ (%) أكبر من مديونية العميل (%)', new.amount, bal;
    end if;
  end if;

  if new.kind = 'invoice' then
    select * into rep from public.profiles where id = cust.rep_id;
    bal := public.rep_balance(cust.rep_id);
    if bal + new.amount > rep.credit_limit then
      raise exception 'مرفوض: المديونية هتبقى % وحد الائتمان %', bal + new.amount, rep.credit_limit;
    end if;
  end if;

  return new;
end $$;

drop trigger if exists tx_guard_ins on public.transactions;
create trigger tx_guard_ins before insert on public.transactions
  for each row execute function public.guard_tx_insert();

-- Only change allowed: admin reviews a pending correction.
create or replace function public.guard_tx_update() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_admin() or not public.can_manage_rep(old.rep_id) then raise exception 'السجلات لا تعدل'; end if;
  if not public.has_perm('review') then raise exception 'مراجعة التصحيح والمرتجعات محتاجة صلاحية'; end if;
  if old.kind = 'return' and new.status = 'approved' and old.amount > public.customer_balance(old.customer_id) then
    raise exception 'المرتجع (%) أكبر من مديونية العميل (%)', old.amount, public.customer_balance(old.customer_id);
  end if;
  if old.status <> 'pending' or new.status not in ('approved','rejected') then
    raise exception 'المسموح فقط مراجعة طلب تصحيح معلق';
  end if;
  if (new.customer_id, new.rep_id, new.kind, new.amount, coalesce(new.note,''), new.occurred_at, new.created_at, new.created_by)
     is distinct from
     (old.customer_id, old.rep_id, old.kind, old.amount, coalesce(old.note,''), old.occurred_at, old.created_at, old.created_by) then
    raise exception 'السجلات لا تعدل';
  end if;
  new.reviewed_by := auth.uid();
  new.reviewed_at := now();
  return new;
end $$;

drop trigger if exists tx_guard_upd on public.transactions;
create trigger tx_guard_upd before update on public.transactions
  for each row execute function public.guard_tx_update();

create or replace function public.block_delete() returns trigger
language plpgsql as $$
begin
  raise exception 'الحذف ممنوع: السجلات محفوظة للأرشيف';
end $$;

drop trigger if exists tx_no_delete on public.transactions;
create trigger tx_no_delete before delete on public.transactions for each row execute function public.block_delete();
drop trigger if exists customers_no_delete on public.customers;
create trigger customers_no_delete before delete on public.customers for each row execute function public.block_delete();
drop trigger if exists agencies_no_delete on public.agencies;
create trigger agencies_no_delete before delete on public.agencies for each row execute function public.block_delete();
drop trigger if exists profiles_no_delete on public.profiles;
create trigger profiles_no_delete before delete on public.profiles for each row execute function public.block_delete();

create or replace function public.guard_closing_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare me public.profiles;
begin
  if current_setting('alsultan.auto_close', true) = 'on' then
    -- the 6 AM automatic closing (auto_close_days): rep_id and created_at (= the 6 AM cutoff) come from there
    select * into me from public.profiles where id = new.rep_id;
  else
    select * into me from public.profiles where id = auth.uid();
    if me.id is null or not me.active or me.role <> 'rep' then raise exception 'التقفيل للمندوب بس'; end if;
    new.rep_id := me.id;
    new.created_at := now();
  end if;
  -- totals always come from the ledger (everything since his last closing), never from the phone
  select ((min(created_at) at time zone 'Africa/Cairo') - interval '6 hours')::date, -- the day runs 6 AM to 6 AM
         coalesce(sum(amount) filter (where kind = 'collection'), 0),
         coalesce(sum(amount) filter (where kind = 'invoice'), 0),
         coalesce(sum(amount) filter (where kind = 'return'), 0)
    into new.day, new.collections, new.invoices, new.returns
    from public.transactions
   where rep_id = me.id and created_by = me.id and status <> 'rejected' and created_at <= new.created_at
     and created_at > coalesce((select max(c.created_at) from public.day_closings c where c.rep_id = me.id), '-infinity');
  if new.day is null then raise exception 'مفيش حاجة تتقفل'; end if;
  new.remitted := new.collections; -- the cash handed in is the day's collections
  return new;
end $$;
drop trigger if exists closings_guard_ins on public.day_closings;
create trigger closings_guard_ins before insert on public.day_closings for each row execute function public.guard_closing_insert();

-- Reps no longer close their day (Sayed 2026-12-21): every day closes by itself at 6 AM Cairo.
-- Run by cron on the server (hourly, so a missed run catches up); each closing is stamped at the 6 AM cutoff,
-- so entries made after 6 AM stay on the new day. Returns how many closings were made.
create or replace function public.auto_close_days() returns int
language plpgsql security definer set search_path = public as $$
declare cutoff timestamptz; r record; n int := 0;
begin
  cutoff := (date_trunc('day', now() at time zone 'Africa/Cairo') + interval '6 hours') at time zone 'Africa/Cairo';
  if cutoff > now() then cutoff := cutoff - interval '1 day'; end if;
  perform set_config('alsultan.auto_close', 'on', true);
  for r in select p.id from public.profiles p where p.role = 'rep' and exists (
      select 1 from public.transactions t where t.rep_id = p.id and t.created_by = p.id and t.status <> 'rejected' and t.created_at <= cutoff
        and t.created_at > coalesce((select max(c.created_at) from public.day_closings c where c.rep_id = p.id), '-infinity')) loop
    insert into public.day_closings (rep_id, created_at, note) values (r.id, cutoff, 'تقفيل تلقائي 6 الصبح');
    n := n + 1;
  end loop;
  perform set_config('alsultan.auto_close', 'off', true);
  return n;
end $$;
revoke all on function public.auto_close_days() from public, anon, authenticated;
create or replace function public.block_update() returns trigger
language plpgsql as $$ begin raise exception 'التقفيل لا يعدل'; end $$;
drop trigger if exists closings_no_update on public.day_closings;
create trigger closings_no_update before update on public.day_closings for each row execute function public.block_update();
drop trigger if exists closings_no_delete on public.day_closings;
create trigger closings_no_delete before delete on public.day_closings for each row execute function public.block_delete();

-- Add customer in one call (p_debt_type is ignored: the type follows the rep).
-- From a rep it becomes a coding request; the opening balance is kept and posted when the customer gets a code.
-- ---------------------------------------------------------------------
-- App switches the owners flip in the app (الإعدادات والصلاحيات). Start: no coding and no shop photo required,
-- so reps can add many traders fast (Sayed 2026-12-01); turn both on later.
-- ---------------------------------------------------------------------
create table if not exists public.app_settings (
  key text primary key, value jsonb not null, updated_at timestamptz not null default now(), updated_by uuid
);
insert into public.app_settings (key, value) values ('coding_required', 'false'), ('photo_required', 'false'), ('invoice_no_required', 'false') on conflict (key) do nothing;
alter table public.app_settings enable row level security;
drop policy if exists app_settings_select on public.app_settings;
create policy app_settings_select on public.app_settings for select to authenticated using (true);
drop policy if exists app_settings_update on public.app_settings;
create policy app_settings_update on public.app_settings for update to authenticated using (public.is_owner()) with check (public.is_owner());
create or replace function public.app_settings_stamp() returns trigger language plpgsql as $$
begin new.updated_at := now(); new.updated_by := auth.uid(); return new; end $$;
drop trigger if exists app_settings_stamp on public.app_settings;
create trigger app_settings_stamp before update on public.app_settings for each row execute function public.app_settings_stamp();
do $$ begin
  alter publication supabase_realtime add table public.app_settings;
exception when duplicate_object or undefined_object then null; end $$;
create or replace function public.setting_on(k text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select value = 'true'::jsonb from public.app_settings where key = k), true);
$$;

drop function if exists public.add_customer(text, text, text, text, numeric, timestamptz, uuid);
-- A customer can only be coded (activated) when everything is filled in, shop photo included
-- (except reps the owners let skip the photo, e.g. a broken phone camera: profiles.no_photo, DR 2026-12-20).
alter table public.profiles add column if not exists no_photo boolean not null default false;
create or replace function public.customer_missing(c public.customers) returns text
language sql stable as $$
  select nullif(concat_ws('، ',
    case when coalesce(trim(c.name), '') = '' then 'اسم المحل' end,
    case when coalesce(trim(c.owner_name), '') = '' then 'اسم صاحب المحل' end,
    case when coalesce(trim(c.phone), '') = '' then 'التليفون' end,
    case when coalesce(trim(c.location), '') = '' then 'العنوان' end,
    case when coalesce(c.photo, '') = '' and public.setting_on('photo_required')
          and not coalesce((select no_photo from public.profiles where id = c.rep_id), false) then 'صورة المحل' end), '')
$$;

-- One phone number = one customer (compared by digits; +20 / 0020 means 0).
create or replace function public.norm_phone(p text) returns text
language sql immutable as $$
  select case when d like '0020%' then '0' || substr(d, 5) when d like '20%' and length(d) = 12 then '0' || substr(d, 3)
              when length(d) = 10 and d like '1%' then '0' || d else d end
  from (select regexp_replace(translate(coalesce(p, ''), '٠١٢٣٤٥٦٧٨٩', '0123456789'), '\D', '', 'g') as d) x
$$;
-- a trader moved to another rep keeps his phone on the new record only (moved_to marks the old one)
drop index if exists public.customers_phone_key;
-- one shop can be served by several reps (e.g. retail + premium): the phone is unique per rep only (DR 2026-12-15)
drop index if exists public.customers_phone_key2;
create unique index if not exists customers_phone_rep_key on public.customers (rep_id, public.norm_phone(phone)) where status not in ('rejected','moved','deleted') and moved_to is null and coalesce(phone, '') <> '';
-- Premium reps (DR/Sayed 2026-12-19): only they may register a shop another rep already has.
-- Every other rep: a phone already registered under ANY rep is refused (unless that rep is premium).
alter table public.profiles add column if not exists premium boolean not null default false;
create or replace function public.phone_conflict(p text, r uuid, except_id uuid default null) returns text
language sql stable security definer set search_path = public as $$
  select case when c.rep_id = r then format('رقم التليفون ده متسجل عند نفس المندوب (%s)', c.name)
              else format('رقم التليفون ده متسجل عند المندوب %s (%s)', rp.full_name, c.name) end
  from public.customers c join public.profiles rp on rp.id = c.rep_id
  where coalesce(trim(p), '') <> '' and public.norm_phone(c.phone) = public.norm_phone(p)
    and c.status not in ('rejected','moved','deleted') and c.moved_to is null
    and (except_id is null or c.id <> except_id)
    and (c.rep_id = r or not (rp.premium or coalesce((select premium from public.profiles where id = r), false)))
  order by (c.rep_id = r) desc limit 1
$$;
drop function if exists public.phone_owner(text);
create or replace function public.phone_owner(p text, r uuid) returns text
language sql stable security definer set search_path = public as $$
  select name from public.customers where rep_id = r and status not in ('rejected','moved','deleted') and moved_to is null and public.norm_phone(phone) = public.norm_phone(p) limit 1
$$;

drop function if exists public.add_customer(text, text, text, text, numeric, timestamptz, uuid, text);
create or replace function public.add_customer(
  p_name text, p_phone text, p_location text, p_debt_type text,
  p_opening numeric, p_opening_date timestamptz, p_rep_id uuid default null, p_owner_name text default null, p_photo text default null
) returns uuid
language plpgsql security invoker set search_path = public as $$
declare c public.customers;
begin
  c.name := trim(p_name); c.owner_name := nullif(trim(p_owner_name),''); c.phone := nullif(trim(p_phone),''); c.location := nullif(trim(p_location),''); c.photo := nullif(p_photo,''); c.rep_id := coalesce(p_rep_id, auth.uid());
  if public.customer_missing(c) is not null then raise exception 'ناقص: %', public.customer_missing(c); end if;
  if public.phone_conflict(c.phone, coalesce(p_rep_id, auth.uid())) is not null then raise exception '%', public.phone_conflict(c.phone, coalesce(p_rep_id, auth.uid())); end if;
  insert into public.customers (rep_id, name, owner_name, phone, location, photo, debt_type, opening_amount, opening_date)
  values (coalesce(p_rep_id, auth.uid()), c.name, c.owner_name, c.phone, c.location, c.photo, p_debt_type,
          greatest(coalesce(p_opening, 0), 0), p_opening_date)
  returning * into c;
  if c.status = 'approved' and c.opening_amount > 0 then
    insert into public.transactions (customer_id, rep_id, kind, amount, note, occurred_at)
    values (c.id, c.rep_id, 'opening', c.opening_amount, 'رصيد افتتاحي', coalesce(c.opening_date, now()));
  end if;
  return c.id;
end $$;

-- Approve (give a code) or refuse a coding request.
create or replace function public.code_customer(p_id uuid, p_approve boolean, p_code text default null) returns void
language plpgsql security invoker set search_path = public as $$
declare c public.customers;
begin
  if not public.has_perm('coding') then raise exception 'تكويد العملاء محتاج صلاحية'; end if;
  select * into c from public.customers where id = p_id;
  if c.id is null or c.status <> 'pending' then raise exception 'الطلب ده اتراجع قبل كده'; end if;
  if p_approve then
    if public.customer_missing(c) is not null then raise exception 'مينفعش يتكوّد، ناقص: %', public.customer_missing(c); end if;
    if coalesce(trim(p_code), '') = '' then raise exception 'اكتب كود العميل'; end if;
    if exists (select 1 from public.customers where code = trim(p_code)) then raise exception 'الكود ده متسجل لعميل تاني'; end if;
    update public.customers set status = 'approved', code = trim(p_code), reviewed_by = auth.uid(), reviewed_at = now() where id = p_id;
    if c.opening_amount > 0 then
      insert into public.transactions (customer_id, rep_id, kind, amount, note, occurred_at)
      values (c.id, c.rep_id, 'opening', c.opening_amount, 'رصيد افتتاحي', least(coalesce(c.opening_date, now()), now()));
    end if;
  else
    update public.customers set status = 'rejected', reviewed_by = auth.uid(), reviewed_at = now() where id = p_id;
  end if;
end $$;

-- ---------------------------------------------------------------------
-- Row Level Security
-- ---------------------------------------------------------------------
-- ---------------------------------------------------------------------
-- Carried balances: the app loads only recent months; for everything before p_before it gets, per customer,
-- the debits still unpaid (FIFO, oldest paid first, like the app), any extra credit, and the last collection.
-- security invoker: RLS decides which customers you see.
-- ---------------------------------------------------------------------
create or replace function public.carried_balances(p_before timestamptz)
returns table (customer_id uuid, rep_id uuid, tx_id uuid, kind text, invoice_no text, occurred_at timestamptz, amount numeric, last_collection timestamptz)
language sql stable security invoker set search_path = public as $$
  with t as (
    select t.*, case when kind in ('collection','return') then -amount else amount end as e
    from public.transactions t where t.status = 'approved' and t.occurred_at < p_before
  ), cr as (
    select customer_id, sum(-e) as credit, max(occurred_at) filter (where kind = 'collection') as last_col
    from t where e < 0 group by customer_id
  ), d as (
    select t.*, sum(e) over (partition by t.customer_id order by t.occurred_at, t.created_at, t.id) as cum
    from t where e > 0
  ), tot as (select customer_id, sum(e) as debit from t where e > 0 group by customer_id)
  select d.customer_id, d.rep_id, d.id, d.kind, d.invoice_no, d.occurred_at,
         least(d.e, d.cum - coalesce(cr.credit, 0)), cr.last_col
  from d left join cr using (customer_id)
  where d.cum - coalesce(cr.credit, 0) > 0.009
  union all
  select cr.customer_id, (select rep_id from public.customers c where c.id = cr.customer_id), null, 'credit', null, null,
         -(cr.credit - coalesce(tot.debit, 0)), cr.last_col
  from cr left join tot using (customer_id)
  where cr.credit - coalesce(tot.debit, 0) > 0.009
  union all
  select cr.customer_id, null, null, 'last', null, null, 0, cr.last_col
  from cr left join tot using (customer_id)
  where cr.credit - coalesce(tot.debit, 0) <= 0.009
    and not exists (select 1 from d where d.customer_id = cr.customer_id and d.cum - cr.credit > 0.009);
$$;

-- ---------------------------------------------------------------------
-- حذف تاجر
-- ---------------------------------------------------------------------
create or replace function public.delete_customer(p_id uuid) returns void
language plpgsql security invoker set search_path = public as $$
begin
  update public.customers set status = 'deleted' where id = p_id;
  if not found then raise exception 'العميل غير موجود'; end if;
end $$;


-- تعديل بيانات التاجر (owners only, checked in guard_customer_update); the phone stays unique per rep
create or replace function public.update_customer_info(p_id uuid, p_name text, p_owner_name text, p_phone text, p_location text) returns void
language plpgsql security invoker set search_path = public as $$
declare c public.customers;
begin
  select * into c from public.customers where id = p_id;
  if c.id is null then raise exception 'العميل غير موجود'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception 'اكتب اسم المحل'; end if;
  if public.norm_phone(p_phone) is distinct from public.norm_phone(c.phone) and public.phone_conflict(p_phone, c.rep_id, p_id) is not null then
    raise exception '%', public.phone_conflict(p_phone, c.rep_id, p_id);
  end if;
  update public.customers set name = trim(p_name), owner_name = nullif(trim(p_owner_name), ''), phone = nullif(trim(p_phone), ''), location = nullif(trim(p_location), '') where id = p_id;
  if not found then raise exception 'تعديل بيانات التاجر للمدير العام بس'; end if;
end $$;
grant execute on function public.update_customer_info(uuid, text, text, text, text) to authenticated;

-- ---------------------------------------------------------------------
-- نقل العملاء لمندوب تاني (owners or 'credit'). p_with_debt:
--   true : the debt goes with the trader; the new rep gets each unpaid invoice with its own date (same overdue)
--   false: the debt stays on the old rep (old record stays with him); the new rep starts the trader at zero
-- A trader with zero balance is simply moved.
-- ---------------------------------------------------------------------
create or replace function public.transfer_customers(p_ids uuid[], p_to uuid, p_with_debt boolean) returns int
language plpgsql security definer set search_path = public as $$
declare
  me public.profiles; dest public.profiles; c public.customers; nid uuid; bal numeric; n int := 0; src text; it record;
begin
  select * into me from public.profiles where id = auth.uid();
  if me.id is null or not me.active or me.role <> 'admin' then raise exception 'الحساب غير مفعل'; end if;
  if not public.has_perm('credit') then raise exception 'نقل العملاء للمحاسب والمدير العام بس'; end if;
  select * into dest from public.profiles where id = p_to;
  if dest.id is null or dest.role <> 'rep' then raise exception 'اختار المندوب'; end if;
  if not public.can_manage_rep(p_to) then raise exception 'المندوب ده مش في توكيلك'; end if;
  perform set_config('alsultan.moving', 'on', true);
  for c in select * from public.customers where id = any(p_ids) for update loop
    if not public.can_manage_rep(c.rep_id) then raise exception 'العميل % مش في توكيلك', c.name; end if;
    if c.status in ('deleted','moved','rejected') then raise exception 'العميل % مش موجود', c.name; end if;
    if c.rep_id = p_to then continue; end if;
    if exists (select 1 from public.transactions where customer_id = c.id and status = 'pending') then
      raise exception 'العميل % عليه طلب لسه مستني المراجعة', c.name;
    end if;
    src := (select full_name from public.profiles where id = c.rep_id);
    bal := public.customer_balance(c.id);
    if abs(bal) <= 0.009 or c.status = 'pending' then
      update public.customers set rep_id = p_to, agency_id = dest.agency_id, debt_type = coalesce(dest.rep_type, c.debt_type) where id = c.id;
    else
      insert into public.customers (rep_id, name, owner_name, phone, location, photo, debt_type, agency_id, code, status, moved_from, reviewed_by, reviewed_at)
      values (p_to, c.name, c.owner_name, null, c.location, c.photo, coalesce(dest.rep_type, c.debt_type), dest.agency_id, null, 'approved', c.id, c.reviewed_by, c.reviewed_at)
      returning id into nid;
      if p_with_debt then
        if bal > 0 then -- each unpaid invoice (FIFO) moves with its own date
          for it in
            with t as (select x.*, case when kind in ('collection','return') then -amount else amount end as e
                       from public.transactions x where x.customer_id = c.id and x.status = 'approved'),
                 cr as (select coalesce(sum(-e), 0) as credit from t where e < 0),
                 d as (select t.*, sum(e) over (order by occurred_at, created_at, id) as cum from t where e > 0)
            select d.occurred_at, d.kind, d.invoice_no, least(d.e, d.cum - cr.credit) as amt from d, cr where d.cum - cr.credit > 0.009 order by d.occurred_at
          loop
            insert into public.transactions (customer_id, rep_id, kind, amount, note, occurred_at)
            values (nid, p_to, 'transfer', round(it.amt, 2), 'منقول من ' || src || case when it.invoice_no is not null then ' · فاتورة ' || it.invoice_no else '' end, it.occurred_at);
          end loop;
        else
          insert into public.transactions (customer_id, rep_id, kind, amount, note) values (nid, p_to, 'transfer', bal, 'رصيد منقول من ' || src);
        end if;
        insert into public.transactions (customer_id, rep_id, kind, amount, note) values (c.id, c.rep_id, 'transfer', -bal, 'اتنقل بمديونيته لـ ' || dest.full_name);
        update public.customers set status = 'moved', moved_to = nid, code = null where id = c.id;
      else
        update public.customers set moved_to = nid, code = null where id = c.id;
      end if;
      update public.customers set code = c.code, phone = c.phone where id = nid;
    end if;
    n := n + 1;
  end loop;
  perform set_config('alsultan.moving', 'off', true);
  return n;
end $$;
grant execute on function public.transfer_customers(uuid[], uuid, boolean) to authenticated;

-- ---------------------------------------------------------------------
-- Cash office (الخزنة): the cashier writes what he actually got for each closing, cash and Vodafone Cash apart.
-- What the rep collected but did not hand in (e.g. stuck in a wallet with a monthly limit) stays on him as custody (عهدة)
-- until a later receipt with no closing ("استلام باقي"). Append-only.
-- ---------------------------------------------------------------------
create table if not exists public.cash_receipts (
  id          uuid primary key default gen_random_uuid(),
  rep_id      uuid not null references public.profiles(id),
  closing_id  uuid references public.day_closings(id),
  cash        numeric(14,2) not null default 0 check (cash >= 0),
  wallet      numeric(14,2) not null default 0 check (wallet >= 0),
  note        text,
  created_by  uuid not null default auth.uid() references public.profiles(id),
  created_at  timestamptz not null default now()
);
create unique index if not exists cash_receipts_closing_key on public.cash_receipts(closing_id) where closing_id is not null;
create index if not exists cash_receipts_rep_idx on public.cash_receipts(rep_id, created_at);

-- عهدة يضيفها المدير العام (Sayed 2026-12-20): money a rep owes the company from before, entered by the owners
-- (positive adds, negative corrects a mistake). It is custody like any shortfall: the cashier receives it the usual way.
create table if not exists public.custody_adds (
  id          uuid primary key default gen_random_uuid(),
  rep_id      uuid not null references public.profiles(id),
  amount      numeric(14,2) not null check (amount <> 0),
  note        text,
  created_by  uuid not null default auth.uid() references public.profiles(id),
  created_at  timestamptz not null default now()
);
create index if not exists custody_adds_rep_idx on public.custody_adds(rep_id, created_at);

create or replace function public.rep_custody(rid uuid) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((select sum(d.collections) from public.day_closings d where d.rep_id = rid and exists (select 1 from public.cash_receipts r where r.closing_id = d.id)), 0)
       - coalesce((select sum(r.cash + r.wallet) from public.cash_receipts r where r.rep_id = rid), 0)
       + coalesce((select sum(a.amount) from public.custody_adds a where a.rep_id = rid), 0);
$$;

create or replace function public.guard_custody_add() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'إضافة العهدة للمدير العام بس'; end if;
  if not exists (select 1 from public.profiles where id = new.rep_id and role = 'rep') then raise exception 'المندوب غير موجود'; end if;
  new.created_by := auth.uid(); new.created_at := now(); new.note := nullif(trim(new.note), '');
  if new.amount < 0 and public.rep_custody(new.rep_id) + new.amount < -0.009 then raise exception 'التخفيض أكبر من العهدة اللي عليه'; end if;
  insert into public.audit_log (entity, entity_id, action, details) values ('custody', new.rep_id::text, 'add', to_jsonb(new));
  return new;
end $$;
drop trigger if exists custody_adds_guard on public.custody_adds;
create trigger custody_adds_guard before insert on public.custody_adds for each row execute function public.guard_custody_add();
alter table public.custody_adds enable row level security;
drop policy if exists custody_adds_select on public.custody_adds;
create policy custody_adds_select on public.custody_adds for select using (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists custody_adds_insert on public.custody_adds;
create policy custody_adds_insert on public.custody_adds for insert with check (public.is_owner());

create or replace function public.guard_receipt_insert() returns trigger
language plpgsql security definer set search_path = public as $$
declare cl public.day_closings; owed numeric;
begin
  if not public.has_perm('cash') then raise exception 'الاستلام لموظف الخزنة بس'; end if;
  if not public.can_manage_rep(new.rep_id) then raise exception 'المندوب ده مش عندك'; end if;
  new.created_by := auth.uid(); new.created_at := now();
  owed := public.rep_custody(new.rep_id);
  if new.closing_id is not null then
    select * into cl from public.day_closings where id = new.closing_id;
    if cl.id is null or cl.rep_id <> new.rep_id then raise exception 'التقفيل ده مش موجود'; end if;
    if exists (select 1 from public.cash_receipts where closing_id = new.closing_id) then raise exception 'التقفيل ده اتسلّم قبل كده'; end if;
    if new.cash + new.wallet > cl.collections + owed + 0.009 then raise exception 'المبلغ أكبر من اللي عند المندوب'; end if;
  else
    if new.cash + new.wallet <= 0 then raise exception 'اكتب المبلغ'; end if;
    if new.cash + new.wallet > owed + 0.009 then raise exception 'المبلغ أكبر من العهدة اللي عند المندوب'; end if;
  end if;
  return new;
end $$;
drop trigger if exists cash_receipts_guard on public.cash_receipts;
create trigger cash_receipts_guard before insert on public.cash_receipts
  for each row execute function public.guard_receipt_insert();

create or replace function public.no_receipt_change() returns trigger
language plpgsql as $$ begin raise exception 'الاستلامات لا تعدل ولا تتمسح'; end $$;
drop trigger if exists cash_receipts_lock on public.cash_receipts;
create trigger cash_receipts_lock before update or delete on public.cash_receipts
  for each row execute function public.no_receipt_change();
drop trigger if exists custody_adds_lock on public.custody_adds;
create trigger custody_adds_lock before update or delete on public.custody_adds
  for each row execute function public.no_receipt_change();

-- تقفيل الخزنة: no fixed hours (like the rep's day). A cash shift covers every receipt of the agency since its
-- last cash closing; closing it sends the sheet to the owners. Totals are computed here:
--   collections = closings received in the shift, before = custody the reps already had,
--   custody = what is still on the reps; collections + before - (cash + wallet) = custody.
create table if not exists public.cash_closings (
  id          uuid primary key default gen_random_uuid(),
  day         date not null default public.cairo_today(),
  agency_id   uuid not null references public.agencies(id),
  from_at     timestamptz,
  collections numeric(14,2) not null default 0,
  before      numeric(14,2) not null default 0,
  cash        numeric(14,2) not null default 0,
  wallet      numeric(14,2) not null default 0,
  custody     numeric(14,2) not null default 0,
  rows        jsonb not null default '[]'::jsonb,
  note        text,
  created_by  uuid not null references public.profiles(id),
  created_at  timestamptz not null default now()
);
alter table public.cash_closings add column if not exists from_at timestamptz;
alter table public.cash_closings add column if not exists before numeric(14,2) not null default 0;
alter table public.cash_closings drop constraint if exists cash_closings_day_agency_id_key;
create index if not exists cash_closings_agency_idx on public.cash_closings(agency_id, created_at);

drop function if exists public.close_cash(date, uuid, text, numeric, jsonb);
create or replace function public.close_cash(p_agency uuid, p_note text, p_rows jsonb)
returns public.cash_closings language plpgsql security definer set search_path = public as $$
declare x public.cash_closings; v_from timestamptz; v_col numeric; v_cash numeric; v_wallet numeric; v_n int; v_now numeric;
begin
  if not public.has_perm('cash') then raise exception 'تقفيل الخزنة لموظف الخزنة بس'; end if;
  if not public.is_owner() and not exists (select 1 from public.profiles me, jsonb_array_elements(me.scopes) s where me.id = auth.uid() and s->>'agency_id' = p_agency::text) then
    raise exception 'التوكيل ده مش عندك';
  end if;
  perform pg_advisory_xact_lock(hashtext('cash:' || p_agency::text));
  select max(created_at) into v_from from public.cash_closings where agency_id = p_agency;
  select count(*), coalesce(sum(r.cash), 0), coalesce(sum(r.wallet), 0),
         coalesce(sum((select d.collections from public.day_closings d where d.id = r.closing_id)), 0)
    into v_n, v_cash, v_wallet, v_col
  from public.cash_receipts r join public.profiles p on p.id = r.rep_id
  where p.agency_id = p_agency and (v_from is null or r.created_at > v_from);
  if v_n = 0 then raise exception 'مفيش استلامات تتقفل'; end if;
  select coalesce(sum(public.rep_custody(p.id)), 0) into v_now from public.profiles p where p.role = 'rep' and p.agency_id = p_agency;
  insert into public.cash_closings (agency_id, from_at, collections, before, cash, wallet, custody, rows, note, created_by)
  values (p_agency, v_from, v_col, v_now - v_col + v_cash + v_wallet, v_cash, v_wallet, v_now, coalesce(p_rows, '[]'::jsonb), nullif(trim(p_note), ''), auth.uid())
  returning * into x;
  return x;
end $$;

alter table public.cash_closings enable row level security;
drop policy if exists cash_closings_select on public.cash_closings;
create policy cash_closings_select on public.cash_closings for select using (
  public.is_owner() or exists (select 1 from public.profiles me, jsonb_array_elements(me.scopes) s where me.id = auth.uid() and me.role = 'admin' and s->>'agency_id' = cash_closings.agency_id::text));

alter table public.cash_receipts enable row level security;
drop policy if exists receipts_select on public.cash_receipts;
create policy receipts_select on public.cash_receipts for select using (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists receipts_insert on public.cash_receipts;
create policy receipts_insert on public.cash_receipts for insert with check (public.has_perm('cash'));

alter table public.profiles     enable row level security;
alter table public.customers    enable row level security;
alter table public.transactions enable row level security;
alter table public.audit_log    enable row level security;
alter table public.agencies     enable row level security;
alter table public.day_closings enable row level security;

drop policy if exists closings_select on public.day_closings;
create policy closings_select on public.day_closings for select using (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists closings_insert on public.day_closings;
create policy closings_insert on public.day_closings for insert with check (rep_id = auth.uid());

-- Agency names are public (the sign-up page lists them; the app hides other agencies from managers).
-- Only owners add or rename agencies.
drop policy if exists agencies_select on public.agencies;
create policy agencies_select on public.agencies for select using (true);
drop policy if exists agencies_insert on public.agencies;
create policy agencies_insert on public.agencies for insert with check (public.is_owner());
drop policy if exists agencies_update on public.agencies;
create policy agencies_update on public.agencies for update using (public.is_owner());
grant select on public.agencies to anon;

drop policy if exists profiles_select on public.profiles;
create policy profiles_select on public.profiles for select using (
  id = auth.uid() or public.can_manage_rep(id) or (public.is_admin() and is_owner));
drop policy if exists profiles_update on public.profiles;
create policy profiles_update on public.profiles for update using (public.can_manage_rep(id));

drop policy if exists customers_select on public.customers;
create policy customers_select on public.customers for select using (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists customers_insert on public.customers;
create policy customers_insert on public.customers for insert with check (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists customers_update on public.customers;
create policy customers_update on public.customers for update using (public.can_manage_rep(rep_id));

drop policy if exists tx_select on public.transactions;
create policy tx_select on public.transactions for select using (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists tx_insert on public.transactions;
create policy tx_insert on public.transactions for insert with check (rep_id = auth.uid() or public.can_manage_rep(rep_id));
drop policy if exists tx_update on public.transactions;
create policy tx_update on public.transactions for update using (public.can_manage_rep(rep_id));

drop policy if exists audit_select on public.audit_log;
create policy audit_select on public.audit_log for select using (public.is_owner());

-- ---------------------------------------------------------------------
-- Realtime (instant updates without refresh)
-- ---------------------------------------------------------------------
do $$ begin
  begin alter publication supabase_realtime add table public.transactions; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.customers;    exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.profiles;     exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.agencies;     exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.day_closings; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.cash_receipts; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.custody_adds; exception when duplicate_object then null; end;
  begin alter publication supabase_realtime add table public.cash_closings; exception when duplicate_object then null; end;
end $$;

-- ---------------------------------------------------------------------
-- After Sayed and Mohamed sign up from the site, make them the owners:
--   update public.profiles set role = 'admin', active = true, is_owner = true, title = 'مدير عام' where username in ('sayed','mohamed');
-- Managers are then set up by the owners from the app's settings page (no SQL needed).
-- (run in SQL editor; the guard trigger allows it because the SQL editor runs as postgres)
-- ---------------------------------------------------------------------

-- ---------------------------------------------------------------------
-- Shop photos (Supabase Storage, private bucket). Path: <uploader id>/<file>.jpg
-- ---------------------------------------------------------------------
do $$ begin
  insert into storage.buckets (id, name, public) values ('shop-photos', 'shop-photos', false) on conflict (id) do nothing;
  drop policy if exists shop_photos_insert on storage.objects;
  create policy shop_photos_insert on storage.objects for insert to authenticated
    with check (bucket_id = 'shop-photos' and (storage.foldername(name))[1] = auth.uid()::text);
  drop policy if exists shop_photos_select on storage.objects;
  create policy shop_photos_select on storage.objects for select to authenticated
    using (bucket_id = 'shop-photos' and exists (select 1 from public.customers c where c.photo = storage.objects.name));
exception when undefined_table or invalid_schema_name or undefined_function then
  raise notice 'storage schema not found, skipping shop-photos bucket';
end $$;

-- ---------------------------------------------------------------------
-- Accounts are made by the owners (no self sign-up): username + password handed to each person.
-- private.create_user does the work (also used by the server's test-accounts command); public.admin_* check
-- that the caller is an owner. The private schema gets no grants, so the API can't call it directly.
-- ---------------------------------------------------------------------
create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create or replace function private.create_user(
  p_username text, p_password text, p_full_name text, p_email_domain text,
  p_role text default 'rep', p_agency uuid default null, p_rep_type text default null,
  p_credit_limit numeric default 0, p_title text default null, p_scopes jsonb default '[]', p_perms jsonb default '[]'
) returns uuid
language plpgsql security definer set search_path = public, extensions, auth as $$
declare uid uuid := gen_random_uuid(); u text := lower(trim(p_username)); em text;
begin
  if u !~ '^[a-z0-9_.\-]{3,30}$' then raise exception 'اسم المستخدم: حروف إنجليزية أو أرقام، من 3 لـ 30'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'كلمة المرور 6 حروف على الأقل'; end if;
  if coalesce(trim(p_full_name), '') = '' then raise exception 'اكتب الاسم'; end if;
  if p_role not in ('rep', 'admin') then raise exception 'نوع الحساب غلط'; end if;
  if p_role = 'rep' and (p_agency is null or p_rep_type not in ('retail', 'wholesale')) then raise exception 'اختار التوكيل ونوع المندوب'; end if;
  em := u || '@' || coalesce(nullif(p_email_domain, ''), 'alsultan.app');
  if exists (select 1 from public.profiles where username = u) or exists (select 1 from auth.users where email = em) then
    raise exception 'اسم المستخدم % موجود', u;
  end if;
  insert into auth.users (instance_id, id, aud, role, email, encrypted_password, email_confirmed_at,
    raw_app_meta_data, raw_user_meta_data, created_at, updated_at,
    confirmation_token, recovery_token, email_change_token_new, email_change)
  values ('00000000-0000-0000-0000-000000000000', uid, 'authenticated', 'authenticated', em, crypt(p_password, gen_salt('bf')), now(),
    '{"provider":"email","providers":["email"]}',
    jsonb_build_object('username', u, 'full_name', trim(p_full_name), 'rep_type', p_rep_type, 'agency_id', p_agency),
    now(), now(), '', '', '', '');
  insert into auth.identities (provider_id, user_id, identity_data, provider, last_sign_in_at, created_at, updated_at)
  values (uid::text, uid, jsonb_build_object('sub', uid::text, 'email', em, 'email_verified', true), 'email', now(), now(), now());
  -- the sign-up trigger made an inactive rep profile; set it up as asked
  update public.profiles set active = true, role = p_role, credit_limit = greatest(coalesce(p_credit_limit, 0), 0),
    title = nullif(trim(coalesce(p_title, '')), ''),
    scopes = case when p_role = 'admin' then coalesce(p_scopes, '[]') else '[]' end,
    perms = case when p_role = 'admin' then coalesce(p_perms, '[]') else '[]' end,
    agency_id = case when p_role = 'rep' then p_agency end, rep_type = case when p_role = 'rep' then p_rep_type end
  where id = uid;
  return uid;
end $$;

create or replace function public.admin_create_user(
  p_username text, p_password text, p_full_name text, p_email_domain text,
  p_role text default 'rep', p_agency uuid default null, p_rep_type text default null,
  p_credit_limit numeric default 0, p_title text default null, p_scopes jsonb default '[]', p_perms jsonb default '[]'
) returns uuid
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner() then raise exception 'إضافة الحسابات للمدير العام بس'; end if;
  return private.create_user(p_username, p_password, p_full_name, p_email_domain, p_role, p_agency, p_rep_type, p_credit_limit, p_title, p_scopes, p_perms);
end $$;

-- forgot password: an owner sets a new one (not for another owner)
create or replace function public.admin_set_password(p_id uuid, p_password text) returns void
language plpgsql security definer set search_path = public, extensions, auth as $$
begin
  if not public.is_owner() then raise exception 'تغيير كلمة المرور للمدير العام بس'; end if;
  if length(coalesce(p_password, '')) < 6 then raise exception 'كلمة المرور 6 حروف على الأقل'; end if;
  if exists (select 1 from public.profiles where id = p_id and is_owner and id <> auth.uid()) then raise exception 'مينفعش تغيّر كلمة مرور مدير عام تاني'; end if;
  update auth.users set encrypted_password = crypt(p_password, gen_salt('bf')), updated_at = now() where id = p_id;
  if not found then raise exception 'الحساب مش موجود'; end if;
  delete from auth.refresh_tokens where user_id::text = p_id::text; -- log the old sessions out
end $$;


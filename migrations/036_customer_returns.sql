-- =============================================================================
-- 036_customer_returns.sql
--
-- Customer returns: goods that a customer really bought and really sent back,
-- recorded with a credit note against the invoice they came from.
--
-- WHY
-- ---
-- A customer bought 500 cartons on credit, paid part of it, and 162 cartons were
-- taken back to sell to cash customers (owner, 2026-12-18). Nothing in the
-- system could record that properly:
--   * `delete_sale` removes the whole invoice AND its payments.
--   * A balance adjustment (027) fixes the debt but not revenue, COGS or stock,
--     so the P&L would count the 162 cartons twice once they are resold.
--   * `record_sale` refuses a negative total (`paid` must lie in 0..total).
--
-- THIS IS NOT 032 COMING BACK
-- ---------------------------
-- 032/033 cancelled WHOLE, UNPAID duplicate invoices and were removed by 034
-- (owner, 2026-11-14: mistakes are deleted, not cancelled). That decision
-- stands. This file is for a different event — a genuine partial return on an
-- invoice that may already be part-paid — and the owner approved it as such on
-- 2026-12-18. New names throughout (`return_of_sale_id`, kind `return_credit`,
-- `CRN-###`) so nothing here can be confused with the erased CN-### records.
--
-- DECISIONS (owner, 2026-12-18)
-- -----------------------------
--   * Admin only — enforced here, not just by hiding the button.
--   * Credited at the price on the original invoice line. The server reads the
--     price; the client only sends a line index and a carton count.
--   * Part of an invoice is allowed. Total returned per line can never exceed
--     what that line invoiced, across all returns against it.
--   * The returned cartons go back into finished goods (they are resold).
--   * The return can be deleted by an admin, which takes the cartons back out —
--     refused if they have already been sold on and stock would go negative.
--
-- HOW A RETURN IS RECORDED — one transaction, `record_customer_return`
-- -------------------------------------------------------------------
--   1. A credit-note SALE (`CRN-###`): same customer, the returned lines with
--      NEGATIVE quantities at the invoice's own prices, total = -V,
--      `return_of_sale_id` = the invoice. The same shape consignment
--      reconciliation already uses, so P&L revenue (sum of totals by date) and
--      COGS (quantity x carton cost) both reverse on the return's date.
--   2. Two `payments` rows of kind 'return_credit' that settle V of the pair
--      against each other: +V on the invoice, -V on the credit note, each
--      pushed into `sales.paid` through `adjust_sale_paid`. The invoice's
--      outstanding drops by V; the credit note reads settled. Every screen that
--      works from `total - paid` (statement, Debtors, aging, payment pickers)
--      is then right without being changed.
--   3. Finished goods: + the returned cartons (`fg_delta_changes`, sign -1 on
--      negative quantities).
--   4. `recompute_customer_balance` — the formula is NOT changed. The credit
--      note contributes (-V - -V) = 0 to the sales term, the invoice's
--      outstanding falls by V, and both legs name a sale so the credit-pool
--      term is untouched. Net effect: the customer's debt falls by V.
--      `docs/balance-reconciliation.sql` therefore needs no change.
--
-- V may not exceed what is still owed on the invoice. A return worth more than
-- the outstanding would leave a credit that is not in the on-account pool, and
-- that is a refund question the owner has not decided. Refused with a message.
--
-- WHAT THIS MOVES IN THE REPORTS (stated before applying, per CLAUDE.md)
-- ----------------------------------------------------------------------
--   * P&L: revenue and COGS fall by the returned lines IN THE RETURN'S PERIOD.
--     The return is dated by the admin (not before the invoice, not in the
--     future); a date in a closed month restates that month.
--   * Debtors / customer balance: fall by V.
--   * Cash Collected: unchanged. The 'return_credit' legs move no money; the
--     client excludes them exactly as it excludes 'credit_applied'.
--   * Finished goods: rise by the returned cartons. Bottle Batches already
--     treats a negative sale line as a "Returned to stock" batch.
--   * Applying this file moves nothing: no row changes until a return exists.
--
-- PROTECTION
-- ----------
-- 'return_credit' legs and credit-note sales can only be written or deleted
-- from inside the two functions here (transaction-local flag checked by
-- triggers, as 033 did). So `delete_payment`, `delete_payment_batch` and
-- `delete_sale` refuse them, and an invoice with a return on it cannot be
-- deleted until the return is (the FK on `return_of_sale_id` also holds it).
--
-- RLS / SECURITY
-- --------------
-- No policy is created, dropped or altered. Both functions are SECURITY
-- INVOKER like `delete_sale`: their writes go through the caller's existing
-- policies (sales_insert_admin, sales_update_admin_manager, payments_insert,
-- sales_delete / payments_delete — admin only, the inventory functions' own
-- gates). On top of that they refuse any caller whose role is not 'admin',
-- with the role coalesced to '' first so a missing profile fails CLOSED (see
-- the null-role note in the README). The flag cannot be set from outside: the
-- triggers read it only in the same transaction, and PostgREST exposes no way
-- to call `set_config` before an insert in one request.
--
-- `payments_kind_shape` is dropped and re-added with one new branch, NOT VALID
-- (as 025 and 034 did): new rows are checked immediately; run the VALIDATE in
-- check 2 afterwards.
--
-- DEPLOY ORDER: apply this BEFORE merging the client. `main` auto-deploys and
-- the client calls `record_customer_return` / `delete_customer_return`. Applied
-- first, the file is inert — nothing calls it.
--
-- Apply in the Supabase SQL Editor. Read the checks at the bottom first.
-- =============================================================================

begin;

-- -----------------------------------------------------------------------------
-- SECTION 1: columns on sales
-- -----------------------------------------------------------------------------

alter table public.sales
  add column if not exists return_of_sale_id bigint references public.sales(id),
  add column if not exists return_reason     text;

comment on column public.sales.return_of_sale_id is
  'Set on a return credit note only: the invoice the goods came from '
  '(migration 036). The foreign key also stops that invoice being deleted '
  'while a return against it exists.';
comment on column public.sales.return_reason is
  'Why the goods came back. Set on the return credit note (migration 036).';

-- Not unique: an invoice can have several returns over time.
create index if not exists sales_return_of_sale_id_idx
  on public.sales (return_of_sale_id)
  where return_of_sale_id is not null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
     where conrelid = 'public.sales'::regclass
       and conname  = 'sales_return_shape'
  ) then
    alter table public.sales add constraint sales_return_shape check (
      return_of_sale_id is null
      or (total < 0 and return_of_sale_id <> id)
    );
  end if;
end $$;

-- -----------------------------------------------------------------------------
-- SECTION 2: numbering — CRN-###, its own sequence
--
-- Never consumes an invoice number, and never reuses a CN-### that 034 erased.
-- Same formatter as invoices (031): pads to 3, never truncates.
-- -----------------------------------------------------------------------------

create sequence if not exists public.return_note_seq start 1;
grant usage on sequence public.return_note_seq to authenticated;

create or replace function public.next_return_note_number()
returns text
language sql
volatile
as $$
  select 'CRN-' || substr(public.format_invoice_number(nextval('public.return_note_seq')), 5);
$$;

grant execute on function public.next_return_note_number() to authenticated;
revoke all on function public.next_return_note_number() from anon, public;

-- -----------------------------------------------------------------------------
-- SECTION 3: payments.kind — the 'return_credit' leg
--
-- 034's three branches verbatim, plus one. A leg always names a sale; it is
-- positive on the invoice and negative on the credit note.
-- -----------------------------------------------------------------------------

alter table public.payments drop constraint if exists payments_kind_shape;
alter table public.payments add constraint payments_kind_shape check (
  "customerId" is not null
  and case kind
        when 'invoice'    then "saleId" is not null and amount > 0
        when 'on_account' then "saleId" is null     and amount > 0
        when 'credit_applied' then
             ("saleId" is not null and amount > 0)
          or ("saleId" is null     and amount < 0)
        when 'return_credit' then "saleId" is not null and amount <> 0
        else false
      end
) not valid;

-- -----------------------------------------------------------------------------
-- SECTION 4: guard triggers
--
-- The flag `northern.customer_return` is set to 'on' with is_local = true by
-- the two functions below, so it lasts only for their transaction.
-- -----------------------------------------------------------------------------

create or replace function public.customer_return_op_active()
returns boolean
language sql
stable
as $$
  select coalesce(current_setting('northern.customer_return', true), '') = 'on';
$$;

create or replace function public.guard_return_credit_payment()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    if new.kind = 'return_credit' and not customer_return_op_active() then
      raise exception 'A return credit can only be recorded through Record return.';
    end if;
    return new;
  end if;
  -- DELETE
  if old.kind = 'return_credit' and not customer_return_op_active() then
    raise exception 'This invoice has a customer return against it. Delete the return (its CRN credit note) first.';
  end if;
  return old;
end;
$$;

create or replace function public.guard_return_note_sale()
returns trigger
language plpgsql
set search_path = public, pg_temp
as $$
begin
  if tg_op = 'INSERT' then
    if new.return_of_sale_id is not null and not customer_return_op_active() then
      raise exception 'A return credit note can only be created through Record return.';
    end if;
    return new;
  end if;
  -- DELETE
  if old.return_of_sale_id is not null and not customer_return_op_active() then
    raise exception 'A return credit note can only be deleted through Delete return.';
  end if;
  return old;
end;
$$;

revoke all on function public.guard_return_credit_payment() from anon, public;
revoke all on function public.guard_return_note_sale()      from anon, public;

drop trigger if exists payments_return_credit_guard on public.payments;
create trigger payments_return_credit_guard
  before insert or delete on public.payments
  for each row execute function public.guard_return_credit_payment();

drop trigger if exists sales_return_note_guard on public.sales;
create trigger sales_return_note_guard
  before insert or delete on public.sales
  for each row execute function public.guard_return_note_sale();

-- -----------------------------------------------------------------------------
-- SECTION 5: record_customer_return
--
-- p_lines: [{ "line": <0-based index into the invoice's items>, "quantity": n }]
-- The client cannot send a price, a total, a customer or attribution: all of it
-- comes from the invoice row, read under a lock.
--
-- Replay: `p_client_key` is stored on the credit note. A resend (double-tap,
-- retry after a timeout) returns the credit note already made. The check runs
-- AFTER the invoice lock, so a concurrent resend waits for the first to commit
-- and then finds it.
-- -----------------------------------------------------------------------------

create or replace function public.record_customer_return(
  p_sale_id    bigint,
  p_lines      jsonb,
  p_reason     text,
  p_date       date,
  p_client_key uuid
)
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_role        text;
  v_reason      text;
  v_date        date;
  v_inv         sales;
  v_rn          sales;
  v_items       jsonb := '[]'::jsonb;
  v_value       numeric := 0;
  v_outstanding numeric;
  v_line        jsonb;
  v_idx         int;
  v_qty         numeric;
  v_item        jsonb;
  v_price       numeric;
  v_returned    numeric;
  v_seen        int[] := '{}';
  v_pay_inv     payments;
  v_pay_rn      payments;
  v_changes     jsonb;
  v_inventory   jsonb;
  v_customer    jsonb;
begin
  v_role := coalesce(get_my_role(), '');
  if v_role is distinct from 'admin' then
    raise exception 'record_customer_return: only an admin can record a return';
  end if;

  v_reason := nullif(btrim(coalesce(p_reason, '')), '');
  if v_reason is null then
    raise exception 'record_customer_return: a reason is required';
  end if;

  select * into v_inv from sales where id = p_sale_id for update;
  if not found then
    raise exception 'record_customer_return: sale % not found', p_sale_id;
  end if;

  -- Replay: this exact return already happened.
  if p_client_key is not null then
    select * into v_rn from sales where client_key = p_client_key;
    if found then
      if v_rn.return_of_sale_id is distinct from p_sale_id then
        raise exception 'record_customer_return: request key already used for a different record';
      end if;
      return jsonb_build_object(
        'return_note', to_jsonb(v_rn),
        'invoice',     to_jsonb(v_inv),
        'payments',    coalesce((select jsonb_agg(to_jsonb(p)) from payments p
                                  where p.kind = 'return_credit'
                                    and p.reference = v_rn."invoiceNumber"), '[]'::jsonb),
        'customer',    recompute_customer_balance(v_inv."customerId"),
        'inventory',   current_inventory(),
        'replayed',    true
      );
    end if;
  end if;

  if v_inv.return_of_sale_id is not null or coalesce(v_inv.total, 0) <= 0 then
    raise exception 'record_customer_return: % is a credit note, not an invoice', v_inv."invoiceNumber";
  end if;

  if exists (select 1 from consignment_movements where sale_id = p_sale_id) then
    raise exception 'record_customer_return: % is linked to consignment stock and must be handled from the Consignment view', v_inv."invoiceNumber";
  end if;
  if exists (select 1 from customers where id = v_inv."customerId" and is_consignee) then
    raise exception 'record_customer_return: this customer is a consignment shop — use Consignment → Return instead';
  end if;

  if p_lines is null or jsonb_typeof(p_lines) <> 'array' or jsonb_array_length(p_lines) = 0 then
    raise exception 'record_customer_return: enter at least one carton to return';
  end if;

  v_date := coalesce(p_date, current_date);
  if v_date < v_inv.date::date then
    raise exception 'record_customer_return: a return cannot be dated before its invoice (%)', v_inv.date;
  end if;
  if v_date > current_date + 1 then
    raise exception 'record_customer_return: a return cannot be dated in the future (got %)', v_date;
  end if;

  for v_line in select * from jsonb_array_elements(p_lines) loop
    v_idx := (v_line ->> 'line')::int;
    v_qty := (v_line ->> 'quantity')::numeric;

    if v_idx is null or v_idx < 0 or v_idx >= jsonb_array_length(coalesce(v_inv.items, '[]'::jsonb)) then
      raise exception 'record_customer_return: line % is not on %', v_idx, v_inv."invoiceNumber";
    end if;
    if v_idx = any(v_seen) then
      raise exception 'record_customer_return: line % listed twice', v_idx;
    end if;
    v_seen := v_seen || v_idx;

    if v_qty is null or v_qty <= 0 or v_qty <> trunc(v_qty) then
      raise exception 'record_customer_return: quantity must be a whole number above 0 (got %)', v_qty;
    end if;

    v_item  := v_inv.items -> v_idx;
    v_price := (v_item ->> 'price')::numeric;
    if coalesce((v_item ->> 'quantity')::numeric, 0) <= 0 or v_price is null or v_price <= 0 then
      raise exception 'record_customer_return: line % of % has no returnable quantity or price', v_idx, v_inv."invoiceNumber";
    end if;

    -- Already returned from this line by earlier credit notes.
    select coalesce(sum(-((it ->> 'quantity')::numeric)), 0)
      into v_returned
      from sales r, jsonb_array_elements(r.items) as it
     where r.return_of_sale_id = v_inv.id
       and (it ->> 'returnOfLine')::int = v_idx;

    if v_returned + v_qty > (v_item ->> 'quantity')::numeric then
      raise exception 'record_customer_return: % invoiced % carton(s) of % on that line and % already returned — cannot return % more',
        v_inv."invoiceNumber", (v_item ->> 'quantity')::numeric, v_item ->> 'size', v_returned, v_qty;
    end if;

    v_items := v_items || jsonb_build_array(jsonb_build_object(
      'size',         v_item ->> 'size',
      'quantity',     -v_qty,
      'price',        v_price,
      'subtotal',     round(-v_qty * v_price, 2),
      'returnOfLine', v_idx
    ));
    v_value := v_value + round(v_qty * v_price, 2);
  end loop;

  v_outstanding := coalesce(v_inv.total, 0) - coalesce(v_inv.paid, 0);
  if v_value > v_outstanding then
    raise exception 'record_customer_return: the return is worth KES % but only KES % is still owed on %. A return worth more than the debt on the invoice is not supported.',
      v_value, v_outstanding, v_inv."invoiceNumber";
  end if;

  perform set_config('northern.customer_return', 'on', true);

  insert into sales ("customerId", date, items, total, paid, status, method,
                     created_by, client_key, "invoiceNumber", return_of_sale_id, return_reason)
  values (v_inv."customerId", v_date, v_items, -v_value, 0, 'pending', null,
          auth.uid(), p_client_key, next_return_note_number(), v_inv.id, v_reason)
  returning * into v_rn;

  -- Settle V of the pair against each other.
  insert into payments ("saleId", "customerId", date, amount, method, reference, created_by, kind)
  values (v_inv.id, v_inv."customerId", v_date, v_value, null, v_rn."invoiceNumber", auth.uid(), 'return_credit')
  returning * into v_pay_inv;

  insert into payments ("saleId", "customerId", date, amount, method, reference, created_by, kind)
  values (v_rn.id, v_inv."customerId", v_date, -v_value, null, v_rn."invoiceNumber", auth.uid(), 'return_credit')
  returning * into v_pay_rn;

  perform adjust_sale_paid(v_inv.id, v_value);
  perform adjust_sale_paid(v_rn.id, -v_value);

  perform set_config('northern.customer_return', 'off', true);

  -- Cartons back into finished goods: sign -1 on negative quantities = +.
  v_changes := fg_delta_changes(v_items, -1);
  if jsonb_array_length(v_changes) > 0 then
    v_inventory := apply_inventory_deltas(v_changes);
  else
    v_inventory := current_inventory();
  end if;

  v_customer := recompute_customer_balance(v_inv."customerId");

  select * into v_inv from sales where id = v_inv.id;
  select * into v_rn  from sales where id = v_rn.id;

  return jsonb_build_object(
    'return_note', to_jsonb(v_rn),
    'invoice',     to_jsonb(v_inv),
    'payments',    jsonb_build_array(to_jsonb(v_pay_inv), to_jsonb(v_pay_rn)),
    'customer',    v_customer,
    'inventory',   v_inventory
  );
end;
$$;

grant execute on function public.record_customer_return(bigint, jsonb, text, date, uuid) to authenticated;
revoke all on function public.record_customer_return(bigint, jsonb, text, date, uuid) from anon, public;

-- -----------------------------------------------------------------------------
-- SECTION 6: delete_customer_return
--
-- Exact inverse: the two legs, the credit note, V off the invoice's paid, the
-- cartons back OUT of finished goods (refused if that would go negative — they
-- have been sold on), balance recomputed. Lock order: invoice, then credit
-- note (sales before customers, as every money function).
-- -----------------------------------------------------------------------------

create or replace function public.delete_customer_return(p_return_id bigint)
returns jsonb
language plpgsql
set search_path = public, pg_temp
as $$
declare
  v_role      text;
  v_inv_id    bigint;
  v_inv       sales;
  v_rn        sales;
  v_value     numeric;
  v_count     int;
  v_changes   jsonb;
  v_inventory jsonb;
  v_customer  jsonb;
begin
  v_role := coalesce(get_my_role(), '');
  if v_role is distinct from 'admin' then
    raise exception 'delete_customer_return: only an admin can delete a return';
  end if;

  select return_of_sale_id into v_inv_id from sales where id = p_return_id;
  if not found then
    raise exception 'delete_customer_return: sale % not found', p_return_id;
  end if;
  if v_inv_id is null then
    raise exception 'delete_customer_return: sale % is not a return credit note', p_return_id;
  end if;

  select * into v_inv from sales where id = v_inv_id    for update;
  select * into v_rn  from sales where id = p_return_id for update;

  v_value := -v_rn.total;

  perform set_config('northern.customer_return', 'on', true);

  delete from payments
   where kind = 'return_credit'
     and reference = v_rn."invoiceNumber"
     and "saleId" in (v_inv.id, v_rn.id);
  get diagnostics v_count = row_count;
  if v_count <> 2 then
    raise exception 'delete_customer_return: expected 2 settlement legs for %, found %', v_rn."invoiceNumber", v_count;
  end if;

  delete from sales where id = v_rn.id;
  get diagnostics v_count = row_count;
  if v_count = 0 then
    raise exception 'delete_customer_return: not permitted to delete %', v_rn."invoiceNumber";
  end if;

  perform set_config('northern.customer_return', 'off', true);

  perform adjust_sale_paid(v_inv.id, -v_value);

  -- Cartons back out: sign +1 on negative quantities = -.
  v_changes := fg_delta_changes(v_rn.items, 1);
  if jsonb_array_length(v_changes) > 0 then
    v_inventory := apply_inventory_deltas(v_changes);
    perform assert_stock_not_negative(v_inventory, v_changes, 'delete_customer_return');
  else
    v_inventory := current_inventory();
  end if;

  v_customer := recompute_customer_balance(v_inv."customerId");

  select * into v_inv from sales where id = v_inv.id;

  return jsonb_build_object(
    'deleted_id', v_rn.id,
    'invoice',    to_jsonb(v_inv),
    'customer',   v_customer,
    'inventory',  v_inventory
  );
end;
$$;

grant execute on function public.delete_customer_return(bigint) to authenticated;
revoke all on function public.delete_customer_return(bigint) from anon, public;

commit;


-- =============================================================================
-- AFTER APPLYING — verify it LANDED, not merely that it ran. Run each query ON
-- ITS OWN (the SQL Editor shows only the last result).
--
-- 1. Everything exists. Expect 2 | 2 | 2 | 1 | 1:
--
--      select
--        (select count(*) from pg_proc where proname in
--           ('record_customer_return', 'delete_customer_return'))        as functions,
--        (select count(*) from pg_trigger where tgname in
--           ('payments_return_credit_guard', 'sales_return_note_guard')) as triggers,
--        (select count(*) from information_schema.columns
--          where table_name = 'sales'
--            and column_name in ('return_of_sale_id', 'return_reason'))  as columns,
--        (select count(*) from pg_class where relname = 'return_note_seq') as sequences,
--        (select count(*) from pg_constraint where conname = 'sales_return_shape') as shape;
--
-- 2. Validate the kind constraint. Pre-flight first, expect 0:
--
--      select count(*) from payments
--       where not ("customerId" is not null and case kind
--         when 'invoice' then "saleId" is not null and amount > 0
--         when 'on_account' then "saleId" is null and amount > 0
--         when 'credit_applied' then ("saleId" is not null and amount > 0)
--                                 or ("saleId" is null and amount < 0)
--         when 'return_credit' then "saleId" is not null and amount <> 0
--         else false end);
--
--    Then, only if it returned 0:
--
--      alter table payments validate constraint payments_kind_shape;
--
-- 3. The admin gate fails CLOSED. As a non-admin (or with no profile), in a
--    transaction that is rolled back. Use a REAL invoice id — with a fake one a
--    gate that failed open is stopped by "not found" instead, which reads like
--    a refusal and is not one. Expect "only an admin can record a return":
--
--      begin;
--      set local role authenticated;
--      select set_config('request.jwt.claims', '{"sub":"00000000-0000-0000-0000-000000000000"}', true);
--      select record_customer_return(<real invoice id>, '[{"line":0,"quantity":1}]', 'probe', current_date, null);
--      rollback;
--
-- 4. The legs cannot be written from outside. Expect "A return credit can only
--    be recorded through Record return.":
--
--      begin;
--      insert into payments ("saleId", "customerId", date, amount, kind)
--      select id, "customerId", current_date, 1, 'return_credit' from sales where total > 0 limit 1;
--      rollback;
--
-- 5. In the app, after the client is merged: record a 1-carton return on any
--    invoice, check the customer's balance and the size's finished goods moved
--    by exactly that, delete it, check both moved back. Then the real one.
-- =============================================================================

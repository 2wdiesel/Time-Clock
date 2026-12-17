-- =====================================================================
--  Shop Time Clock — update 12: Time off
--  Employees add their own days off (no approval needed).
--  The office sees a Time off tab (month calendar, "Off today",
--  "Coming up") and can add entries for call-ins.
--  An owner can turn the whole feature on or off in Settings
--  (app_flags 'time_off', starts ON).
--  Safe to run more than once. Run AFTER update 11.
-- =====================================================================

create table if not exists time_off (
  id           uuid primary key default gen_random_uuid(),
  employee_id  uuid not null references employees(id) on delete cascade,
  start_date   date not null,
  end_date     date not null,
  kind         text not null default 'off' check (kind in ('off', 'vacation', 'sick', 'callin')),
  note         text,
  added_by     text,          -- office person who added it (null = the employee)
  created_at   timestamptz not null default now(),
  constraint time_off_order check (end_date >= start_date),
  constraint time_off_len check (end_date - start_date <= 92)
);
create index if not exists time_off_emp on time_off(employee_id, start_date);
create index if not exists time_off_range on time_off(start_date, end_date);
alter table time_off enable row level security;
revoke all on time_off from anon, authenticated;

create table if not exists app_flags (
  key   text primary key,
  "on"  boolean not null default true,
  updated_at timestamptz not null default now(),
  updated_by text
);
alter table app_flags enable row level security;
revoke all on app_flags from anon, authenticated;
insert into app_flags(key, "on") values ('time_off', true) on conflict (key) do nothing;

grant select, insert, update, delete on time_off, app_flags to service_role;

-- ---------- helpers ----------

create or replace function _flag(p_key text) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select "on" from app_flags where key = p_key), false)
$$;

create or replace function _time_off_json(t time_off, p_name text) returns jsonb
language sql immutable as $$
  select jsonb_build_object('id', t.id, 'employee_id', t.employee_id, 'name', p_name,
    'start_date', t.start_date, 'end_date', t.end_date, 'kind', t.kind, 'note', t.note,
    'added_by', t.added_by)
$$;

create or replace function _time_off_check(p_emp uuid, p_start date, p_end date, p_kind text, p_skip uuid) returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if p_start is null then raise exception 'Pick a first day off.'; end if;
  if p_end is null or p_end < p_start then raise exception 'The last day can''t be before the first day.'; end if;
  if p_end - p_start > 92 then raise exception 'That''s too long. Add up to 3 months at a time.'; end if;
  if coalesce(p_kind, 'off') not in ('off', 'vacation', 'sick', 'callin') then raise exception 'Pick a type of time off.'; end if;
  if exists (select 1 from time_off where employee_id = p_emp and id is distinct from p_skip
             and start_date <= p_end and end_date >= p_start) then
    raise exception 'Those days overlap time off that''s already on the calendar.';
  end if;
end $$;

-- ---------- employee ----------

-- Is time off turned on, and my time off from last week on.
create or replace function emp_time_off(p_token text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e employees;
begin
  e := _emp(p_token);
  if not _flag('time_off') then return jsonb_build_object('enabled', false, 'items', '[]'::jsonb); end if;
  return jsonb_build_object('enabled', true, 'today', _shop_today(),
    'items', coalesce((select jsonb_agg(_time_off_json(t, e.name) order by t.start_date)
      from time_off t where t.employee_id = e.id and t.end_date >= _week_start(_shop_today()) - 7), '[]'::jsonb));
end $$;

create or replace function emp_add_time_off(p_token text, p_start date, p_end date, p_kind text, p_note text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare e employees; t time_off;
begin
  e := _emp(p_token);
  if not _flag('time_off') then raise exception 'Time off is turned off. Ask the office.'; end if;
  if p_start < _shop_today() then raise exception 'Pick today or a later day. Ask the office to add past days.'; end if;
  if p_start > _shop_today() + 366 then raise exception 'Pick a day within the next year.'; end if;
  perform _time_off_check(e.id, p_start, coalesce(p_end, p_start), p_kind, null);
  insert into time_off(employee_id, start_date, end_date, kind, note)
    values (e.id, p_start, coalesce(p_end, p_start), coalesce(p_kind, 'off'), nullif(left(trim(coalesce(p_note, '')), 200), ''))
    returning * into t;
  return _time_off_json(t, e.name);
end $$;

-- Employees can remove their own entries that haven't started yet.
create or replace function emp_remove_time_off(p_token text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
declare e employees;
begin
  e := _emp(p_token);
  delete from time_off where id = p_id and employee_id = e.id and added_by is null and start_date >= _shop_today();
  if not found then raise exception 'You can only remove days off you added that haven''t started yet. Ask the office.'; end if;
end $$;

-- ---------- office ----------

-- Time off that touches p_from..p_to for one shop (null = all shops).
create or replace function admin_time_off(p_tok text, p_from date, p_to date, p_shop uuid) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_tok);
  return jsonb_build_object('enabled', _flag('time_off'), 'today', _shop_today(),
    'items', coalesce((select jsonb_agg(_time_off_json(t, e.name) order by t.start_date, lower(e.name))
      from time_off t join employees e on e.id = t.employee_id
      where t.start_date <= p_to and t.end_date >= p_from
        and (p_shop is null or e.shop_id = p_shop)), '[]'::jsonb));
end $$;

create or replace function admin_add_time_off(p_tok text, p_employee uuid, p_start date, p_end date,
                                              p_kind text, p_note text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare a admins; e employees; t time_off;
begin
  a := _admin(p_tok);
  select * into e from employees where id = p_employee;
  if not found then raise exception 'Employee not found.'; end if;
  perform _time_off_check(e.id, p_start, coalesce(p_end, p_start), p_kind, null);
  insert into time_off(employee_id, start_date, end_date, kind, note, added_by)
    values (e.id, p_start, coalesce(p_end, p_start), coalesce(p_kind, 'off'),
            nullif(left(trim(coalesce(p_note, '')), 200), ''), a.name)
    returning * into t;
  return _time_off_json(t, e.name);
end $$;

create or replace function admin_remove_time_off(p_tok text, p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_tok);
  delete from time_off where id = p_id;
  if not found then raise exception 'That time off was already removed.'; end if;
end $$;

-- On/off switches (owner only to change).
create or replace function admin_flags(p_tok text) returns jsonb
language plpgsql security definer set search_path = public as $$
begin
  perform _admin(p_tok);
  return coalesce((select jsonb_object_agg(key, "on") from app_flags), '{}'::jsonb);
end $$;

create or replace function admin_set_flag(p_tok text, p_key text, p_on boolean) returns void
language plpgsql security definer set search_path = public as $$
declare a admins;
begin
  a := _owner(p_tok);
  if p_key not in ('time_off') then raise exception 'Unknown setting.'; end if;
  insert into app_flags(key, "on", updated_at, updated_by) values (p_key, coalesce(p_on, false), now(), a.name)
  on conflict (key) do update set "on" = excluded."on", updated_at = now(), updated_by = a.name;
end $$;

revoke all on function _flag(text), _time_off_check(uuid, date, date, text, uuid) from public, anon, authenticated;
grant execute on function emp_time_off(text), emp_add_time_off(text, date, date, text, text),
  emp_remove_time_off(text, uuid), admin_time_off(text, date, date, uuid),
  admin_add_time_off(text, uuid, date, date, text, text), admin_remove_time_off(text, uuid),
  admin_flags(text), admin_set_flag(text, text, boolean) to anon, authenticated;

create or replace function public.update_active_academic_session_dates(
  p_session_id uuid,
  p_starts_on date,
  p_ends_on date
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  selected_session public.academic_sessions%rowtype;
begin
  if not public.is_super_admin() then
    raise exception 'Only an active Super Admin can change current session dates';
  end if;
  if p_starts_on is null or p_ends_on is null or p_starts_on > p_ends_on then
    raise exception 'Provide a valid current session date range';
  end if;

  select session.* into selected_session
  from public.academic_sessions as session
  where session.id = p_session_id
    and session.is_active
  for update;
  if not found then
    raise exception 'Only the active academic session can be edited';
  end if;

  if exists (
    select 1
    from public.academic_terms as term
    where term.session_id = selected_session.id
      and (term.starts_on < p_starts_on or term.ends_on > p_ends_on)
  ) or exists (
    select 1
    from public.school_calendar_events as calendar_event
    where calendar_event.session_id = selected_session.id
      and (calendar_event.starts_on < p_starts_on or calendar_event.ends_on > p_ends_on)
  ) then
    raise exception 'Session dates must include all existing term and calendar dates';
  end if;

  if selected_session.starts_on = p_starts_on and selected_session.ends_on = p_ends_on then
    return;
  end if;

  update public.academic_sessions
  set starts_on = p_starts_on,
      ends_on = p_ends_on
  where id = selected_session.id;
end
$$;

revoke update on table public.academic_sessions from authenticated;
revoke execute on function public.update_active_academic_session_dates(uuid, date, date)
  from public, anon;
grant execute on function public.update_active_academic_session_dates(uuid, date, date)
  to authenticated;

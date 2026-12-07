create or replace function public.reissue_class_result_reports_with_attendance(
  p_finalization_id uuid,
  p_reason text
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_finalization public.class_result_finalizations%rowtype;
  source_report record;
  matching_term public.academic_terms%rowtype;
  baseline_days integer;
  baseline_cutoff date;
  has_baseline boolean;
  current_present integer;
  current_scheduled integer;
  new_finalization_id uuid;
  new_revision integer;
  report_count integer;
  changed_report_count integer := 0;
  present_days_updated_count integer := 0;
  scheduled_days_updated_count integer := 0;
  publication_timestamp timestamptz := clock_timestamp();
begin
  if not public.is_super_admin() then
    raise exception 'Only an active Super Admin can reissue published attendance reports';
  end if;
  if length(trim(coalesce(p_reason, ''))) < 5 then
    raise exception 'A reason of at least five characters is required to reissue published attendance reports';
  end if;

  select finalization.* into source_finalization
  from public.class_result_finalizations as finalization
  where finalization.id = p_finalization_id
  for update;
  if not found then
    raise exception 'The published results revision could not be found';
  end if;

  if not exists (
    select 1
    from public.class_result_publications as publication
    where publication.finalization_id = source_finalization.id
  ) then
    raise exception 'Only published results can have attendance reports reissued';
  end if;
  if exists (
    select 1
    from public.class_result_finalizations as later_finalization
    where later_finalization.class_id = source_finalization.class_id
      and later_finalization.session_id = source_finalization.session_id
      and later_finalization.term_id = source_finalization.term_id
      and later_finalization.stream is not distinct from source_finalization.stream
      and later_finalization.revision > source_finalization.revision
  ) then
    raise exception 'Only the latest published results revision can be reissued';
  end if;
  if exists (
    select 1
    from public.results as result
    join public.enrollments as enrollment on enrollment.id = result.enrollment_id
    join public.assessment_schemas as assessment on assessment.id = result.schema_id
    where enrollment.class_id = source_finalization.class_id
      and enrollment.session_id = source_finalization.session_id
      and enrollment.stream is not distinct from source_finalization.stream
      and assessment.term_id = source_finalization.term_id
      and assessment.stream is not distinct from source_finalization.stream
      and result.status = 'draft'
  ) then
    raise exception 'Resolve or discard pending result drafts before reissuing attendance reports';
  end if;

  select term.* into matching_term
  from public.academic_terms as term
  where term.id = source_finalization.term_id
    and term.session_id = source_finalization.session_id;
  if not found then
    raise exception 'The academic term for this report could not be found';
  end if;

  select count(*)::integer into current_scheduled
  from generate_series(
    matching_term.starts_on,
    matching_term.ends_on,
    interval '1 day'
  ) as scheduled_day(day)
  where extract(isodow from scheduled_day.day)::smallint = any(matching_term.open_weekdays)
    and not exists (
      select 1
      from public.school_calendar_events as calendar_event
      where calendar_event.session_id = source_finalization.session_id
        and (calendar_event.term_id is null or calendar_event.term_id = source_finalization.term_id)
        and scheduled_day.day::date between calendar_event.starts_on and calendar_event.ends_on
        and (calendar_event.kind <> 'event' or not calendar_event.school_open)
    );

  select count(*)::integer into report_count
  from public.published_report_cards as report
  where report.finalization_id = source_finalization.id;
  if report_count = 0
    or jsonb_typeof(source_finalization.result_snapshot) is distinct from 'array' then
    raise exception 'The published report set is incomplete and cannot be reissued safely';
  end if;
  if jsonb_array_length(source_finalization.result_snapshot) <> report_count then
    raise exception 'The published report set is incomplete and cannot be reissued safely';
  end if;

  select coalesce(max(finalization.revision), 0) + 1
  into new_revision
  from public.class_result_finalizations as finalization
  where finalization.class_id = source_finalization.class_id
    and finalization.session_id = source_finalization.session_id
    and finalization.term_id = source_finalization.term_id
    and finalization.stream is not distinct from source_finalization.stream;

  insert into public.class_result_finalizations (
    class_id,
    session_id,
    term_id,
    stream,
    revision,
    finalized_by,
    finalized_at,
    result_snapshot
  )
  values (
    source_finalization.class_id,
    source_finalization.session_id,
    source_finalization.term_id,
    source_finalization.stream,
    new_revision,
    auth.uid(),
    publication_timestamp,
    source_finalization.result_snapshot
  )
  returning id into new_finalization_id;

  insert into public.class_result_publications (
    finalization_id,
    published_by,
    published_at
  )
  values (
    new_finalization_id,
    auth.uid(),
    publication_timestamp
  );

  for source_report in
    select report.*
    from public.published_report_cards as report
    where report.finalization_id = source_finalization.id
    order by report.enrollment_id
  loop
    select baseline.days_present, baseline.cutoff_date
    into baseline_days, baseline_cutoff
    from public.attendance_baselines as baseline
    where baseline.enrollment_id = source_report.enrollment_id
      and baseline.term_id = source_finalization.term_id;
    has_baseline := found;

    if has_baseline then
      select baseline_days + count(*) filter (where attendance.status = 'present')
      into current_present
      from public.attendance_records as attendance
      where attendance.enrollment_id = source_report.enrollment_id
        and attendance.term_id = source_finalization.term_id
        and attendance.attendance_date > baseline_cutoff;
    else
      select count(*) filter (where attendance.status = 'present')
      into current_present
      from public.attendance_records as attendance
      where attendance.enrollment_id = source_report.enrollment_id
        and attendance.term_id = source_finalization.term_id;
    end if;

    if current_present > current_scheduled then
      raise exception 'Historical and daily attendance exceeds the scheduled school days for this term';
    end if;
    if current_present is distinct from source_report.attendance_present then
      present_days_updated_count := present_days_updated_count + 1;
    end if;
    if current_scheduled is distinct from source_report.attendance_scheduled then
      scheduled_days_updated_count := scheduled_days_updated_count + 1;
    end if;
    if current_present is distinct from source_report.attendance_present
      or current_scheduled is distinct from source_report.attendance_scheduled then
      changed_report_count := changed_report_count + 1;
    end if;

    insert into public.published_report_cards (
      enrollment_id,
      finalization_id,
      overall_percentage,
      class_position,
      attendance_present,
      attendance_scheduled,
      snapshot,
      published_at
    )
    values (
      source_report.enrollment_id,
      new_finalization_id,
      source_report.overall_percentage,
      source_report.class_position,
      current_present,
      current_scheduled,
      jsonb_set(
        jsonb_set(
          jsonb_set(
            source_report.snapshot,
            '{attendance_present}',
            to_jsonb(current_present),
            true
          ),
          '{attendance_scheduled}',
          to_jsonb(current_scheduled),
          true
        ),
        '{published_at}',
        to_jsonb(publication_timestamp),
        true
      ),
      publication_timestamp
    );
  end loop;

  if changed_report_count = 0 then
    raise exception 'Attendance and scheduled school days have not changed since the latest report publication';
  end if;

  insert into public.audit_logs (
    actor_user_id,
    action,
    target_type,
    target_id,
    reason,
    change_summary
  )
  values (
    auth.uid(),
    'results.attendance_reports_reissued',
    'class_result_finalization',
    new_finalization_id::text,
    trim(p_reason),
    jsonb_build_object(
      'source_finalization_id', source_finalization.id,
      'class_id', source_finalization.class_id,
      'session_id', source_finalization.session_id,
      'term_id', source_finalization.term_id,
      'stream', source_finalization.stream,
      'source_revision', source_finalization.revision,
      'revision', new_revision,
      'report_count', report_count,
      'attendance_updated_reports', present_days_updated_count,
      'scheduled_days_updated_reports', scheduled_days_updated_count,
      'reports_updated', changed_report_count,
      'marks_changed', false
    )
  );

  return new_revision;
end
$$;

revoke execute on function public.reissue_class_result_reports_with_attendance(uuid, text)
  from public, anon;
grant execute on function public.reissue_class_result_reports_with_attendance(uuid, text)
  to authenticated;

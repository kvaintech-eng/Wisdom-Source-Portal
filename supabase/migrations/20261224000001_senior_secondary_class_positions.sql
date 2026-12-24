alter table public.published_report_cards
  add column department_position integer
    check (department_position is null or department_position > 0),
  add column overall_class_position integer
    check (overall_class_position is null or overall_class_position > 0);

create or replace function private.sss_stream_publications_complete(
  p_class_id uuid,
  p_session_id uuid,
  p_term_id uuid,
  p_current_finalization_id uuid default null
)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  with active_streams as (
    select distinct enrollment.stream
    from public.enrollments as enrollment
    where enrollment.class_id = p_class_id
      and enrollment.session_id = p_session_id
      and enrollment.status = 'active'
      and enrollment.stream is not null
  ),
  latest_finalizations as (
    select distinct on (finalization.stream)
      finalization.id,
      finalization.stream,
      finalization.result_snapshot
    from public.class_result_finalizations as finalization
    join active_streams on active_streams.stream = finalization.stream
    where finalization.class_id = p_class_id
      and finalization.session_id = p_session_id
      and finalization.term_id = p_term_id
      and exists (
        select 1
        from public.class_result_publications as publication
        where publication.finalization_id = finalization.id
      )
    order by finalization.stream, finalization.revision desc
  ),
  complete_streams as (
    select latest.stream
    from latest_finalizations as latest
    where jsonb_typeof(latest.result_snapshot) = 'array'
      and jsonb_array_length(latest.result_snapshot) = (
        select count(*)::integer
        from public.enrollments as enrollment
        where enrollment.class_id = p_class_id
          and enrollment.session_id = p_session_id
          and enrollment.status = 'active'
          and enrollment.stream = latest.stream
      )
      and not exists (
        select 1
        from public.enrollments as enrollment
        where enrollment.class_id = p_class_id
          and enrollment.session_id = p_session_id
          and enrollment.status = 'active'
          and enrollment.stream = latest.stream
          and not exists (
            select 1
            from jsonb_array_elements(latest.result_snapshot) as entry(value)
            where entry.value ->> 'enrollment_id' = enrollment.id::text
          )
      )
      and (
        latest.id = p_current_finalization_id
        or (
          select count(*)::integer
          from public.published_report_cards as report
          where report.finalization_id = latest.id
        ) = jsonb_array_length(latest.result_snapshot)
      )
  )
  select exists (select 1 from active_streams)
    and not exists (
      select 1
      from active_streams
      left join complete_streams using (stream)
      where complete_streams.stream is null
    );
$$;

create or replace function private.sss_overall_class_position(
  p_class_id uuid,
  p_session_id uuid,
  p_term_id uuid,
  p_current_finalization_id uuid,
  p_percentage numeric
)
returns integer
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  calculated_position integer;
begin
  if p_percentage is null
    or not private.sss_stream_publications_complete(
      p_class_id,
      p_session_id,
      p_term_id,
      p_current_finalization_id
    ) then
    return null;
  end if;

  with active_streams as (
    select distinct enrollment.stream
    from public.enrollments as enrollment
    where enrollment.class_id = p_class_id
      and enrollment.session_id = p_session_id
      and enrollment.status = 'active'
      and enrollment.stream is not null
  ),
  latest_finalizations as (
    select distinct on (finalization.stream)
      finalization.result_snapshot
    from public.class_result_finalizations as finalization
    join active_streams on active_streams.stream = finalization.stream
    where finalization.class_id = p_class_id
      and finalization.session_id = p_session_id
      and finalization.term_id = p_term_id
      and exists (
        select 1
        from public.class_result_publications as publication
        where publication.finalization_id = finalization.id
      )
    order by finalization.stream, finalization.revision desc
  )
  select count(*)::integer + 1
  into calculated_position
  from latest_finalizations as latest
  cross join lateral jsonb_array_elements(latest.result_snapshot) as entry(value)
  where (entry.value ->> 'percentage')::numeric > p_percentage;

  return calculated_position;
end
$$;

revoke all on function private.sss_stream_publications_complete(uuid, uuid, uuid, uuid)
  from public, anon, authenticated;
revoke all on function private.sss_overall_class_position(uuid, uuid, uuid, uuid, numeric)
  from public, anon, authenticated;

alter table public.published_report_cards
  disable trigger published_report_cards_are_immutable;

update public.published_report_cards as report
set
  department_position = report.class_position,
  class_size = coalesce((
    select nullif(count(*)::integer, 0)
    from public.enrollments as enrollment
    where enrollment.class_id = finalization.class_id
      and enrollment.session_id = finalization.session_id
      and enrollment.status = 'active'
      and enrollment.stream is not null
  ), report.class_size)
from public.class_result_finalizations as finalization
where finalization.id = report.finalization_id
  and finalization.stream is not null;

with latest_finalizations as (
  select distinct on (
    finalization.class_id,
    finalization.session_id,
    finalization.term_id,
    finalization.stream
  )
    finalization.*
  from public.class_result_finalizations as finalization
  where finalization.stream is not null
    and exists (
      select 1
      from public.class_result_publications as publication
      where publication.finalization_id = finalization.id
    )
  order by
    finalization.class_id,
    finalization.session_id,
    finalization.term_id,
    finalization.stream,
    finalization.revision desc
)
update public.published_report_cards as report
set overall_class_position = private.sss_overall_class_position(
  finalization.class_id,
  finalization.session_id,
  finalization.term_id,
  null,
  report.overall_percentage
)
from latest_finalizations as finalization
where finalization.id = report.finalization_id;

alter table public.published_report_cards
  enable trigger published_report_cards_are_immutable;

create or replace function public.set_published_report_class_size()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_finalization public.class_result_finalizations%rowtype;
begin
  select finalization.* into source_finalization
  from public.class_result_finalizations as finalization
  where finalization.id = new.finalization_id;
  if not found then
    raise exception 'A published report must reference a class results finalization';
  end if;

  if source_finalization.stream is null then
    if jsonb_typeof(source_finalization.result_snapshot) is distinct from 'array'
      or jsonb_array_length(source_finalization.result_snapshot) = 0 then
      raise exception 'A published report must reference a non-empty class results snapshot';
    end if;
    new.class_size := jsonb_array_length(source_finalization.result_snapshot);
    new.department_position := null;
    new.overall_class_position := null;
  else
    select count(*)::integer into new.class_size
    from public.enrollments as enrollment
    where enrollment.class_id = source_finalization.class_id
      and enrollment.session_id = source_finalization.session_id
      and enrollment.status = 'active'
      and enrollment.stream is not null;
    new.department_position := new.class_position;
    new.overall_class_position := private.sss_overall_class_position(
      source_finalization.class_id,
      source_finalization.session_id,
      source_finalization.term_id,
      source_finalization.id,
      new.overall_percentage
    );
  end if;

  new.snapshot := coalesce(new.snapshot, '{}'::jsonb) || jsonb_build_object(
    'department_position', new.department_position,
    'overall_class_position', new.overall_class_position
  );
  return new;
end
$$;

revoke execute on function public.set_published_report_class_size() from public, anon, authenticated;

create or replace function private.reissue_completed_sss_positions(
  p_class_id uuid,
  p_session_id uuid,
  p_term_id uuid,
  p_current_stream text,
  p_current_finalization_id uuid
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  source_finalization public.class_result_finalizations%rowtype;
  source_report_count integer;
  expected_class_size integer;
  next_revision integer;
  new_finalization_id uuid;
  publication_timestamp timestamptz;
begin
  if p_current_stream is null
    or p_current_stream not in ('Science', 'Art', 'Commercial')
    or not private.sss_stream_publications_complete(
      p_class_id,
      p_session_id,
      p_term_id,
      p_current_finalization_id
    ) then
    return;
  end if;

  select count(*)::integer into expected_class_size
  from public.enrollments as enrollment
  where enrollment.class_id = p_class_id
    and enrollment.session_id = p_session_id
    and enrollment.status = 'active'
    and enrollment.stream is not null;

  for source_finalization in
    select distinct on (finalization.stream) finalization.*
    from public.class_result_finalizations as finalization
    where finalization.class_id = p_class_id
      and finalization.session_id = p_session_id
      and finalization.term_id = p_term_id
      and finalization.stream is not null
      and finalization.stream <> p_current_stream
      and exists (
        select 1
        from public.class_result_publications as publication
        where publication.finalization_id = finalization.id
      )
    order by finalization.stream, finalization.revision desc
  loop
    select count(*)::integer into source_report_count
    from public.published_report_cards as report
    where report.finalization_id = source_finalization.id;
    if source_report_count <> jsonb_array_length(source_finalization.result_snapshot) then
      raise exception 'A stream report set is incomplete and cannot be reissued safely';
    end if;

    if not exists (
      select 1
      from public.published_report_cards as report
      where report.finalization_id = source_finalization.id
        and (
          report.class_size is distinct from expected_class_size
          or report.department_position is distinct from report.class_position
          or report.overall_class_position is distinct from private.sss_overall_class_position(
            p_class_id,
            p_session_id,
            p_term_id,
            p_current_finalization_id,
            report.overall_percentage
          )
        )
    ) then
      continue;
    end if;

    select coalesce(max(finalization.revision), 0) + 1
    into next_revision
    from public.class_result_finalizations as finalization
    where finalization.class_id = p_class_id
      and finalization.session_id = p_session_id
      and finalization.term_id = p_term_id
      and finalization.stream = source_finalization.stream;

    publication_timestamp := clock_timestamp();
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
      p_class_id,
      p_session_id,
      p_term_id,
      source_finalization.stream,
      next_revision,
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
    values (new_finalization_id, auth.uid(), publication_timestamp);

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
    select
      report.enrollment_id,
      new_finalization_id,
      report.overall_percentage,
      report.class_position,
      report.attendance_present,
      report.attendance_scheduled,
      jsonb_set(
        report.snapshot,
        '{published_at}',
        to_jsonb(publication_timestamp),
        true
      ),
      publication_timestamp
    from public.published_report_cards as report
    where report.finalization_id = source_finalization.id;

    insert into public.audit_logs (
      actor_user_id,
      action,
      target_type,
      target_id,
      change_summary
    )
    values (
      auth.uid(),
      'results.sss_class_positions_reissued',
      'class_result_finalization',
      new_finalization_id::text,
      jsonb_build_object(
        'class_id', p_class_id,
        'session_id', p_session_id,
        'term_id', p_term_id,
        'stream', source_finalization.stream,
        'source_finalization_id', source_finalization.id,
        'revision', next_revision,
        'overall_positions_recalculated', true,
        'marks_changed', false
      )
    );
  end loop;
end
$$;

revoke execute on function private.reissue_completed_sss_positions(
  uuid, uuid, uuid, text, uuid
) from public, anon, authenticated;

create function pg_temp.patch_result_function(
  p_function regprocedure,
  p_old text,
  p_new text
)
returns void
language plpgsql
as $$
declare
  function_source text := pg_get_functiondef(p_function);
begin
  if position(p_old in function_source) = 0 then
    raise exception 'Could not apply senior secondary position patch to %', p_function;
  end if;
  execute replace(function_source, p_old, p_new);
end
$$;

select pg_temp.patch_result_function(
  'public.publish_class_results(uuid,uuid,uuid,jsonb)'::regprocedure,
  $old$  if p_teacher_comments is null or jsonb_typeof(p_teacher_comments) <> 'object' then$old$,
  $new$  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(
      p_class_id::text || ':' || p_session_id::text || ':' || p_term_id::text,
      0
    )
  );
  if p_teacher_comments is null or jsonb_typeof(p_teacher_comments) <> 'object' then$new$
);

select pg_temp.patch_result_function(
  'public.publish_class_results(uuid,uuid,uuid,jsonb)'::regprocedure,
  $old$  return finalization_id;$old$,
  $new$  perform private.reissue_completed_sss_positions(
    p_class_id,
    p_session_id,
    p_term_id,
    nullif(current_setting('app.result_stream', true), ''),
    finalization_id
  );
  return finalization_id;$new$
);

drop function pg_temp.patch_result_function(regprocedure, text, text);

notify pgrst, 'reload schema';

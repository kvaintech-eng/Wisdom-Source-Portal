create or replace function public.remove_unused_class_assessment_subject(
  p_class_id uuid,
  p_session_id uuid,
  p_term_id uuid,
  p_stream text,
  p_subject_id uuid
)
returns integer
language plpgsql
security definer
set search_path = ''
as $$
declare
  removed_count integer;
begin
  if not public.is_super_admin() then
    raise exception 'Only an active Super Admin can remove a class subject configuration';
  end if;

  perform 1
  from public.assessment_schemas as assessment
  where assessment.class_id = p_class_id
    and assessment.session_id = p_session_id
    and assessment.term_id = p_term_id
    and assessment.stream is not distinct from p_stream
    and assessment.subject_id = p_subject_id
  for update;

  if not found then
    raise exception 'The subject is not configured for this class, session, term, and stream';
  end if;

  if exists (
    select 1
    from public.results as result
    join public.assessment_schemas as assessment on assessment.id = result.schema_id
    where assessment.class_id = p_class_id
      and assessment.session_id = p_session_id
      and assessment.term_id = p_term_id
      and assessment.stream is not distinct from p_stream
      and assessment.subject_id = p_subject_id
  ) then
    raise exception 'This subject has saved marks and cannot be removed; correct its assessment setup instead';
  end if;

  delete from public.assessment_schemas as assessment
  where assessment.class_id = p_class_id
    and assessment.session_id = p_session_id
    and assessment.term_id = p_term_id
    and assessment.stream is not distinct from p_stream
    and assessment.subject_id = p_subject_id;

  get diagnostics removed_count = row_count;

  insert into public.audit_logs (
    actor_user_id,
    action,
    target_type,
    target_id,
    change_summary
  )
  values (
    auth.uid(),
    'assessment_schemas.class_subject_removed',
    'assessment_schema',
    p_subject_id::text,
    jsonb_build_object(
      'class_id', p_class_id,
      'session_id', p_session_id,
      'term_id', p_term_id,
      'stream', p_stream,
      'subject_id', p_subject_id,
      'versions_removed', removed_count
    )
  );

  return removed_count;
end
$$;

revoke delete on table public.assessment_schemas from authenticated;
revoke execute on function public.remove_unused_class_assessment_subject(uuid, uuid, uuid, text, uuid)
  from public, anon;
grant execute on function public.remove_unused_class_assessment_subject(uuid, uuid, uuid, text, uuid)
  to authenticated;

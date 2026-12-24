do $$
declare
  function_definition text;
  function_pattern constant text :=
    $pattern$(select latest\.\*[[:space:]]+from public\.assessment_schemas as latest[[:space:]]+where latest\.class_id = p_class_id[[:space:]]+and latest\.session_id = p_session_id[[:space:]]+and latest\.term_id = p_term_id[[:space:]]+)(and latest\.version = \()$pattern$;
  matching_fragments integer;
begin
  select pg_get_functiondef(
    'public.publish_class_results(uuid,uuid,uuid,jsonb)'::regprocedure
  ) into function_definition;

  select count(*) into matching_fragments
  from regexp_matches(function_definition, function_pattern, 'g');
  if matching_fragments <> 1 then
    raise exception 'Could not uniquely locate the stream-scoped publication subject check';
  end if;

  function_definition := regexp_replace(
    function_definition,
    function_pattern,
    $replacement$\1and latest.stream is not distinct from nullif(current_setting('app.result_stream', true), '')
        \2$replacement$
  );
  execute function_definition;
end
$$;

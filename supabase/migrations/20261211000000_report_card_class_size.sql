alter table public.published_report_cards
  add column class_size integer;

alter table public.published_report_cards
  disable trigger published_report_cards_are_immutable;

update public.published_report_cards as report
set class_size = coalesce(
  case
    when jsonb_typeof(finalization.result_snapshot) = 'array'
      then jsonb_array_length(finalization.result_snapshot)
  end,
  (
    select count(*)::integer
    from public.published_report_cards as matching_report
    where matching_report.finalization_id = report.finalization_id
  )
)
from public.class_result_finalizations as finalization
where finalization.id = report.finalization_id;

alter table public.published_report_cards
  enable trigger published_report_cards_are_immutable;

alter table public.published_report_cards
  alter column class_size set not null,
  add constraint published_report_cards_class_size_positive check (class_size > 0);

create or replace function public.set_published_report_class_size()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  result_snapshot jsonb;
begin
  select finalization.result_snapshot into result_snapshot
  from public.class_result_finalizations as finalization
  where finalization.id = new.finalization_id;

  if jsonb_typeof(result_snapshot) is distinct from 'array'
    or jsonb_array_length(result_snapshot) = 0 then
    raise exception 'A published report must reference a non-empty class results snapshot';
  end if;

  new.class_size := jsonb_array_length(result_snapshot);
  return new;
end
$$;

create trigger published_report_cards_set_class_size
before insert on public.published_report_cards
for each row execute function public.set_published_report_class_size();

revoke execute on function public.set_published_report_class_size() from public, anon, authenticated;

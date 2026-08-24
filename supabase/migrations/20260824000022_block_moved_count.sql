-- How many times a plan has been rescheduled after it was first placed.
--
-- This is the strongest scheduling signal the app was throwing away. "The user moved this three
-- times" says more about when a task really belongs than any stated preference — but nothing
-- recorded it: `updated_at` moves for every edit (including simply ticking a task done), so it
-- cannot tell a reschedule from a completion.
--
-- A trigger, not handler code, because a block's time is moved from three places — the planner's
-- update_task, a drag/edit in the app, and the satellite commute/buffer blocks that follow a task
-- when it moves. One rule at the table covers all of them and cannot be forgotten by a new caller.

alter table time_blocks add column if not exists moved_count int not null default 0;

comment on column time_blocks.moved_count is
  'Times this block''s start_at changed after creation — a reschedule count, read by the planner''s per-task recall.';

create or replace function bump_moved_count() returns trigger
language plpgsql
as $$
begin
  if new.start_at is distinct from old.start_at then
    new.moved_count := coalesce(old.moved_count, 0) + 1;
  end if;
  return new;
end;
$$;

create trigger time_blocks_bump_moved_count
  before update on time_blocks
  for each row
  execute function bump_moved_count();

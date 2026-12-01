-- Ephemeral audio and transcript broadcasts for devices signed in as the same owner.
-- The remote: topic continues to allow server-originated notifications only.
begin;

create policy remote_dictation_receive on realtime.messages
for select to authenticated
using (extension = 'broadcast' and realtime.topic() = 'dictation:' || (select auth.uid())::text);

create policy remote_dictation_send on realtime.messages
for insert to authenticated
with check (extension = 'broadcast' and realtime.topic() = 'dictation:' || (select auth.uid())::text);

commit;

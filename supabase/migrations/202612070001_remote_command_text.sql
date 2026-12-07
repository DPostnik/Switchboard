-- Long messages (meeting transcripts) from the web client and the phone. Apply once after the existing migrations.
-- 1,000,000 bytes stays under Codex's per-message cap of 1,048,576 characters (a byte count never exceeds the character count).
begin;
alter table public.remote_commands drop constraint remote_commands_text_check;
alter table public.remote_commands add constraint remote_commands_text_check check (octet_length(text) <= 1000000);
commit;

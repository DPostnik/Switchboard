-- restart: the phone asks Switchboard on the Mac to restart once every chat is idle.
-- Additive: older phones never send it; older Macs reject it as an unknown command.
-- It belongs to no chat: chat is 'app:' || id; project stays any project the Mac shares (commands_insert policy).
begin;
alter table public.remote_commands drop constraint remote_commands_kind_check;
alter table public.remote_commands add constraint remote_commands_kind_check
    check (kind in ('send','stop','allow','deny','create','configure','file','answer','queue','interrupt','restore','search','restart'));
alter table public.remote_commands add constraint remote_restart_valid check (
    kind <> 'restart' or (chat = 'app:' || id::text and text = '' and approval is null and turn is null
        and photos is null and settings is null and answers is null)
);
create function public.remote_restart_version() returns integer
language sql stable security invoker set search_path = '' as $$ select 1; $$;
revoke all on function public.remote_restart_version() from public;
grant execute on function public.remote_restart_version() to authenticated;
notify pgrst, 'reload schema';
commit;

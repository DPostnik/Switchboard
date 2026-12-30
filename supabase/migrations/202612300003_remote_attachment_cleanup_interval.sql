begin;
select cron.schedule('switchboard-attachment-cleanup', '*/15 * * * *',
                     'select public.cleanup_remote_attachments()');
commit;

-- Reasoning effort choice in remote chat settings (`create` and `configure`). Apply once after 202611050001_remote_interactions.sql.
-- Additive: older clients omit `effort`; the Mac validates the chosen level against the model's supported efforts.
begin;
create or replace function public.valid_remote_options(value jsonb) returns boolean
language sql immutable set search_path = '' as $$
    select coalesce(jsonb_typeof(value) = 'object'
        and jsonb_typeof(value->'model') = 'string'
        and octet_length(value->>'model') between 1 and 200
        and (value - 'model' - 'access' - 'role' - 'addOns' - 'effort') = '{}'::jsonb
        and (not (value ? 'access') or value->'access' = 'null'::jsonb or value->>'access' in ('standard','fullAccess'))
        and (not (value ? 'role') or value->'role' = 'null'::jsonb
             or (jsonb_typeof(value->'role') = 'string' and octet_length(value->>'role') between 1 and 200))
        and (not (value ? 'effort') or value->'effort' = 'null'::jsonb
             or (jsonb_typeof(value->'effort') = 'string' and octet_length(value->>'effort') between 1 and 64))
        and (not (value ? 'addOns') or value->'addOns' = 'null'::jsonb
             or (jsonb_typeof(value->'addOns') = 'array' and jsonb_array_length(value->'addOns') <= 8
                 and not exists (select 1 from jsonb_array_elements(value->'addOns') item
                                 where jsonb_typeof(item) <> 'string' or octet_length(item #>> '{}') not between 1 and 64))), false);
$$;
notify pgrst, 'reload schema';
commit;

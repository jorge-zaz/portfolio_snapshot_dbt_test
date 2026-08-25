-- models/staging/stg_field_change_item.sql
select
    f.id                                as field_change_item_id,
    f.field_changes_encoded_key_own     as activity_key,
    f.field_changes_integer_idx         as change_position,
    f.field_detail_key,
    f.field_change_name,

    f.original_value                    as original_value_raw,
    f.new_value                         as new_value_raw,

    {{ mambu_millis_to_ts('original_value') }}  as original_value_ts,
    {{ mambu_millis_to_ts('new_value') }}       as new_value_ts

from {{ source('mambu', 'field_change_item') }} as f

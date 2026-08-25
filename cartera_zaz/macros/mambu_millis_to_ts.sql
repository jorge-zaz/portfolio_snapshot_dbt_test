{% macro mambu_millis_to_ts(col) -%}
case
    when regexp_contains({{ col }}, r'^\d{13}$')
    then timestamp_millis(cast({{ col }} as int64))
end
{%- endmacro %}
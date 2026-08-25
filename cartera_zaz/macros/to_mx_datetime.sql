-- macros/to_mx_datetime.sql
{% macro to_mx_datetime(col) %}
    {% if target.type == 'bigquery' %}
        datetime(timestamp({{ col }}), 'America/Mexico_City')
    {% elif target.type == 'duckdb' %}
        timezone('America/Mexico_City', {{ col }}::timestamptz)
    {% endif %}
{% endmacro %}
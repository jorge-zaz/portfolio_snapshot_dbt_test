{% macro waterfall_allocation(
    component,
    total_paid_column,
    due_column,
    partition_by='banking_key',
    order_by='due_date'
) %}
    sum({{ due_column }}) over (
        partition by {{ partition_by }}
        order by {{ order_by }}
        rows between unbounded preceding and current row
    ) as cumulative_{{ component }}_due,

    greatest(
        {{ total_paid_column }} - coalesce(sum({{ due_column }}) over (
            partition by {{ partition_by }}
            order by {{ order_by }}
            rows between unbounded preceding and 1 preceding
        ), 0),
        0
    ) as available_for_{{ component }}_installment,

    least(
        greatest(
            {{ total_paid_column }} - coalesce(sum({{ due_column }}) over (
                partition by {{ partition_by }}
                order by {{ order_by }}
                rows between unbounded preceding and 1 preceding
            ), 0),
            0
        ),
        {{ due_column }}
    ) as {{ component }}_paid_installment
{% endmacro %}
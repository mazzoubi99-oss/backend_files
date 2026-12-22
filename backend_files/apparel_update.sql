-- متجر الملابس والأحذية: الإرجاع من الفاتورة، والمرتجعات في تقرير المبيعات.
-- شغّله مرة على كل قاعدة بيانات (المحلية والكلاود). آمن لإعادة التشغيل.
BEGIN;
SET LOCAL search_path TO public;

CREATE TABLE IF NOT EXISTS public."CashInvoices" (
    id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);
CREATE TABLE IF NOT EXISTS public."Categories" (
    id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE OR REPLACE FUNCTION public.warehouse_decimal(p_value text)
RETURNS numeric LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN p_value ~ '^[+-]?[0-9]{1,18}(\.[0-9]{1,18})?$'
                THEN p_value::numeric END;
$$;

CREATE OR REPLACE FUNCTION public.get_sales_report(
	p_pos_manager_id text DEFAULT NULL::text,
	p_pos_id text DEFAULT NULL::text,
	p_user_id text DEFAULT NULL::text,
	p_date_from bigint DEFAULT NULL::bigint,
	p_date_to bigint DEFAULT NULL::bigint)
    RETURNS TABLE(category_id text, ar_name text, item_price numeric, sold_qty numeric, sell_price numeric, total_sales numeric, total_discount numeric, discount numeric, purchase_price numeric, quantity_type text, serial_no text, package_items_quantity numeric)
    LANGUAGE 'sql'
    COST 100
    VOLATILE PARALLEL UNSAFE
    ROWS 1000

AS $BODY$
SELECT
    cat.id AS category_id,
    cat.data ->> 'ar_name' AS ar_name,
    (cat.data ->> 'itemPrice')::numeric AS item_price,

    -- المرتجعات والمواد المستلمة بالتبديل تُطرح من المبيعات
    SUM(
        sale.sign * CASE
            WHEN (item->>'isPackage')::boolean THEN
                (item->>'quantity')::numeric *
                COALESCE((cat.data->>'packageItemsQuantity')::numeric, 1)
            ELSE
                (item->>'quantity')::numeric
        END
    ) AS sold_qty,

    COALESCE(AVG((item->>'price')::numeric) FILTER (WHERE sale.sign = 1),
             AVG((item->>'price')::numeric)) AS sell_price,

    SUM(sale.sign * (item->>'totalPrice')::numeric) AS total_sales,

    SUM(sale.sign * (item->>'discountAmount')::numeric) AS total_discount,

    SUM(sale.sign * (c.data ->>'discountAmount')::numeric) AS discount,

    (cat.data ->>'purchasePrice')::numeric AS purchase_price,

    cat.data ->>'quantityType' AS quantity_type,

    cat.data ->>'serialNo' AS serial_no,

    COALESCE((cat.data ->>'packageItemsQuantity')::numeric,1) AS package_items_quantity

FROM public."CashInvoices" c
CROSS JOIN LATERAL (SELECT CASE WHEN c.data->>'type' = '11' THEN -1 ELSE 1 END AS sign) sale
CROSS JOIN LATERAL jsonb_array_elements(c.data->'cartItems') item
JOIN public."Categories" cat
    ON cat.id = item->>'categoryId'

WHERE
    (p_pos_manager_id IS NULL OR p_pos_manager_id = '' OR c.data->>'posManagerId' = p_pos_manager_id)
AND (p_pos_id IS NULL OR p_pos_id = '' OR c.data->>'posId' = p_pos_id)
AND (p_user_id IS NULL OR p_user_id = '' OR c.data->>'lastUpdateByUserId' = p_user_id)
AND (p_date_from IS NULL OR (c.data->>'date')::bigint >= p_date_from)
AND (p_date_to IS NULL OR (c.data->>'date')::bigint <= p_date_to)
AND c.data->>'type' IS NOT NULL
-- الدفع المختلط يحفظ نسخة لكل طريقة دفع. تُحسب المواد مرة واحدة
AND COALESCE(c.data->>'warehouseTenderCopy', '') <> 'true'

GROUP BY
    cat.id,
    cat.data ->> 'ar_name',
    cat.data ->> 'itemPrice',
    cat.data ->> 'purchasePrice',
    cat.data ->> 'quantityType',
    cat.data ->> 'serialNo',
    cat.data ->> 'packageItemsQuantity'

ORDER BY ar_name;
$BODY$;

-- فهارس الإرجاع من الفاتورة وتعريف الموديلات
CREATE INDEX IF NOT EXISTS idx_cash_invoices_return_original
    ON public."CashInvoices" ((data->'cartItems'->0->>'originalInvoiceId'))
    WHERE data->>'type' = '11';
CREATE INDEX IF NOT EXISTS idx_cash_invoices_branch_bill
    ON public."CashInvoices" ((data->>'posId'), (data->>'billNo'));
CREATE INDEX IF NOT EXISTS idx_categories_sub_item
    ON public."Categories" ((data->>'subItemId'));
CREATE INDEX IF NOT EXISTS idx_categories_branch_serial
    ON public."Categories" ((data->>'posId'), (data->>'serialNo'));
COMMIT;

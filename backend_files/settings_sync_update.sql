-- Stops a store settings change on both ends from holding back invoices.
-- Safe to re-run. Run on the cloud database and on each branch database.
BEGIN;
CREATE OR REPLACE FUNCTION apply_shared_sync_document(change jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    collection_name text := change->>'collection';
    doc_id text := change->>'document_id';
    manager text := change->>'manager_id';
    branch text := change->>'branch_id';
    task bigint := (change->>'task_id')::bigint;
    action text := change->>'action';
    incoming jsonb := NULLIF(change->'data', 'null');
    previous jsonb := NULLIF(NULLIF(change->'before', 'null'), '{}');
    current_doc jsonb;
    saved jsonb;
    field text;
    value jsonb;
    prior_sync_flag text;
    counters constant text[] := ARRAY[
        'invoiceCount', 'purchaseInvoiceCount', 'returnPurchaseInvoiceCount',
        'billOfExchangeCount', 'invoicePaymentCount', 'receiptVoucherCount',
        'entryVoucherCount', 'releaseVoucherCount', 'defectiveVoucherCount',
        'changeVoucherCount', 'hallBookCount', 'orderNo', 'reportNo',
        'autoBarcode', 'udate'
    ];
BEGIN
    IF collection_name IS NULL OR (collection_name NOT IN (
        'InstallmentPlans', 'InstallmentItems', 'AttendanceEvents', 'Leaves',
        'DeliveryMethodsPrices', 'MainItemsOptions', 'ExpensesNames',
        'POS_settings', 'IncomingCalls', 'TableServiceHistory'
    ) AND NOT (
        collection_name IN ('Categories','StockVouchers','CategoryTransAction','Stocks','WarehouseStockCounts','WarehouseProductions')
        AND action <> 'delete'
        AND (COALESCE(incoming->>'warehouseSync', '') = 'true'
          OR (collection_name = 'StockVouchers' AND (
                COALESCE(incoming->>'transferId','') <> ''
                OR (doc_id LIKE 'excel-%' AND incoming->>'note' = 'استيراد من اكسل')
          )))
    )) OR NULLIF(manager, '') IS NULL OR NULLIF(branch, '') IS NULL
      OR NULLIF(doc_id, '') IS NULL OR task IS NULL OR task <= 0
      OR action IS NULL OR action NOT IN ('set', 'update', 'delete')
      OR (action <> 'delete' AND jsonb_typeof(incoming) IS DISTINCT FROM 'object')
      OR (collection_name = 'POS_settings' AND doc_id <> branch) THEN
        RAISE EXCEPTION 'Invalid shared sync envelope';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended(
        jsonb_build_array(manager, branch, task)::text, 0
    ));
    SELECT r.envelope INTO saved FROM shared_sync_receipts r
    WHERE r.manager_id = manager AND r.branch_id = branch AND r.task_id = task;
    IF FOUND THEN
        IF saved IS DISTINCT FROM change THEN
            RETURN jsonb_build_object('status', 'conflict', 'detail', 'Sync task ID reused');
        END IF;
        RETURN '{"status":"applied"}';
    END IF;

    EXECUTE format('CREATE TABLE IF NOT EXISTS public.%I (
        id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP
    )', collection_name);
    EXECUTE format('SELECT data FROM public.%I WHERE id = $1 FOR UPDATE', collection_name)
        INTO current_doc USING doc_id;

    IF EXISTS (
        SELECT 1 FROM (VALUES (current_doc), (incoming), (previous)) AS versions(doc)
        WHERE (COALESCE(NULLIF(doc->>'p_id',''), NULLIF(doc->>'posId',''), branch) <> branch
           OR COALESCE(NULLIF(doc->>'m_id',''), NULLIF(doc->>'posManagerId',''), manager) <> manager)
    ) THEN
        RETURN jsonb_build_object('status','conflict','detail','Document belongs to another branch');
    END IF;

    incoming := incoming - 'warehouseSync';

    IF action = 'delete' THEN
        IF current_doc IS NOT NULL AND current_doc IS DISTINCT FROM COALESCE(previous, incoming) THEN
            RETURN jsonb_build_object('status','conflict','detail','Document changed since deletion');
        END IF;
        saved := NULL;
    ELSIF collection_name = 'POS_settings' AND current_doc IS NULL THEN
        -- The first change of a branch whose settings never reached this database.
        saved := COALESCE(previous, '{}') || incoming;
    ELSIF collection_name = 'POS_settings' THEN
        saved := current_doc;
        FOR field, value IN SELECT key, entry FROM jsonb_each(incoming) AS entries(key, entry) LOOP
            IF field = ANY(counters) THEN
                -- Counters and the edit time only move forward.
                IF (value #>> '{}') ~ '^[0-9]+(\.[0-9]+)?$' AND (
                    COALESCE(current_doc->>field, '') !~ '^[0-9]+(\.[0-9]+)?$'
                    OR (value #>> '{}')::numeric > (current_doc->>field)::numeric
                ) THEN
                    saved := jsonb_set(saved, ARRAY[field], value);
                END IF;
            ELSIF previous IS NULL THEN
                -- Without a snapshot nobody edited this field: only fill gaps.
                IF NOT current_doc ? field THEN
                    saved := jsonb_set(saved, ARRAY[field], value);
                END IF;
            ELSIF previous->field IS DISTINCT FROM value
                  AND current_doc->field IS DISTINCT FROM value THEN
                -- Edited on both ends: the newest edit wins. Queue IDs are edit
                -- times, so both databases compare the same two numbers and agree.
                IF current_doc->field IS NOT DISTINCT FROM previous->field
                   OR task > COALESCE((
                        SELECT max(q.id) FROM public.task_queue q
                        WHERE q.m_id = manager AND q.p_id = branch
                          AND q.collection = 'POS_settings' AND q.doc_id = change->>'document_id'
                          AND q.data ? field
                          AND q.data->field IS DISTINCT FROM q.old_data->field
                   ), 0) THEN
                    saved := jsonb_set(saved, ARRAY[field], value);
                END IF;
            END IF;
        END LOOP;
    ELSIF current_doc IS NOT DISTINCT FROM incoming
          OR current_doc IS NOT DISTINCT FROM previous THEN
        saved := incoming;
    ELSIF collection_name IN ('Categories','StockVouchers','CategoryTransAction','Stocks','WarehouseStockCounts','WarehouseProductions') THEN
        saved := CASE WHEN current_doc IS NULL THEN incoming
                      ELSE merge_warehouse_document(collection_name, current_doc, incoming, previous) END;
    ELSE
        RETURN jsonb_build_object('status','conflict','detail','Document needs reconciliation with its original snapshot');
    END IF;

    prior_sync_flag := current_setting('magic_pos.from_sync', true);
    PERFORM set_config('magic_pos.from_sync', 'true', true);
    IF saved IS NULL THEN
        EXECUTE format('DELETE FROM public.%I WHERE id = $1', collection_name) USING doc_id;
    ELSIF current_doc IS NULL THEN
        EXECUTE format('INSERT INTO public.%I (id, data) VALUES ($1,$2)', collection_name)
            USING doc_id, saved;
    ELSIF saved IS DISTINCT FROM current_doc THEN
        EXECUTE format('UPDATE public.%I SET data = $2, updated_at = CURRENT_TIMESTAMP WHERE id = $1', collection_name)
            USING doc_id, saved;
    END IF;
    PERFORM set_config('magic_pos.from_sync', COALESCE(prior_sync_flag, ''), true);
    INSERT INTO shared_sync_receipts VALUES (manager, branch, task, change);
    RETURN '{"status":"applied"}';
END;
$$;

REVOKE EXECUTE ON FUNCTION apply_shared_sync_document(jsonb) FROM PUBLIC;
COMMIT;

-- Keeps one refused change from holding back a branch's invoices:
-- store settings, invoice creates and invoice edits settle instead of conflicting.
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

-- An invoice create that already reached this database is confirmed, not refused.
CREATE OR REPLACE FUNCTION sync_create_cash_invoice(p_invoice jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    invoice_id_to_apply text := NULLIF(p_invoice->>'id', '');
    original_invoice jsonb;
    current_invoice jsonb;
    outcome jsonb;
    operator jsonb;
BEGIN
    IF invoice_id_to_apply IS NULL OR NULLIF(p_invoice->>'posId', '') IS NULL
       OR NULLIF(p_invoice->>'posManagerId', '') IS NULL
       OR COALESCE(p_invoice->>'date', '') !~ '^[1-9][0-9]*$'
       OR jsonb_typeof(p_invoice->'cartItems') IS DISTINCT FROM 'array'
       OR NOT (p_invoice ? 'sessionId') THEN
        RAISE EXCEPTION 'Missing original invoice identity, date, session or items';
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended('sync-invoice:' || invoice_id_to_apply, 0));
    SELECT invoice_data INTO original_invoice FROM sync_invoice_creates
    WHERE invoice_id = invoice_id_to_apply;
    IF FOUND AND original_invoice = p_invoice THEN
        RETURN jsonb_build_object('success', true, 'invoice_id', invoice_id_to_apply);
    END IF;

    operator := jsonb_build_object(
        'pointOfSaleId', p_invoice->>'posId',
        'posManagerId', p_invoice->>'posManagerId',
        'id', p_invoice->>'userId',
        'name', p_invoice->>'userName',
        'sessionId', p_invoice->>'sessionId'
    );

    -- Serializes existence check with ordinary invoice INSERT/UPDATE writers.
    LOCK TABLE public."CashInvoices" IN SHARE ROW EXCLUSIVE MODE;
    SELECT data INTO current_invoice FROM public."CashInvoices" WHERE id = invoice_id_to_apply;
    IF FOUND THEN
        IF (current_invoice->>'posManagerId', current_invoice->>'posId')
           IS DISTINCT FROM (p_invoice->>'posManagerId', p_invoice->>'posId') THEN
            RETURN jsonb_build_object('success', false, 'message',
                'رقم الفاتورة مستخدم لفاتورة فرع آخر. يلزم مطابقة السجل.');
        END IF;
        -- The copy here stays: later edits arrive as their own changes. Only a
        -- second create of the same invoice, written after this copy, replaces it.
        IF original_invoice IS NOT NULL AND current_invoice IS DISTINCT FROM p_invoice
           AND COALESCE(NULLIF(p_invoice->>'lastUpdateDate', ''), '0')::numeric
             > COALESCE(NULLIF(current_invoice->>'lastUpdateDate', ''), '0')::numeric THEN
            outcome := public.update_invoice(
                p_invoice, p_invoice->'cartItems', operator, false, true);
            IF outcome->>'success' IS DISTINCT FROM 'true' THEN
                RAISE EXCEPTION 'Invoice import failed: %', COALESCE(outcome->>'error', outcome->>'message');
            END IF;
            UPDATE public."CashInvoices"
            SET data = p_invoice, updated_at = CURRENT_TIMESTAMP WHERE id = invoice_id_to_apply;
        END IF;
    ELSIF original_invoice IS NULL THEN
        outcome := public.create_invoice(
            p_invoice, p_invoice->'cartItems', operator,
            false, p_invoice->>'warehouseTenderCopy' IS DISTINCT FROM 'true', true
        );
        IF outcome->>'success' IS DISTINCT FROM 'true' THEN
            RAISE EXCEPTION 'Invoice import failed: %', COALESCE(outcome->>'error', outcome->>'message');
        END IF;

        -- Copy the source document verbatim so rebuilds cannot change business fields.
        UPDATE public."CashInvoices"
        SET data = p_invoice, updated_at = CURRENT_TIMESTAMP
        WHERE id = invoice_id_to_apply;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Invoice import did not write the original invoice ID';
        END IF;
    END IF;

    -- A received invoice that is gone was deleted here, and stays deleted.
    INSERT INTO sync_invoice_creates(invoice_id, invoice_data)
    VALUES (invoice_id_to_apply, p_invoice)
    ON CONFLICT (invoice_id) DO UPDATE SET invoice_data = EXCLUDED.invoice_data;
    RETURN jsonb_build_object('success', true, 'invoice_id', invoice_id_to_apply);
END;
$$;

REVOKE EXECUTE ON FUNCTION sync_create_cash_invoice(jsonb) FROM PUBLIC;

-- An invoice edited on both ends settles on its newest edit. Queue IDs are edit
-- times, so both databases compare the same two numbers and agree.
CREATE OR REPLACE FUNCTION sync_change_cash_invoice(
    p_task bigint, p_manager text, p_branch text, p_id text,
    p_action text, p_before jsonb, p_after jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    receipt jsonb;
    current_invoice jsonb;
    outcome jsonb;
    own_edit bigint;
    envelope jsonb := jsonb_build_object(
        'id', p_id, 'action', p_action, 'before', p_before, 'after', p_after
    );
BEGIN
    IF p_task IS NULL OR p_task <= 0 OR NULLIF(p_id, '') IS NULL
       OR NULLIF(p_manager, '') IS NULL OR NULLIF(p_branch, '') IS NULL
       OR p_action IS NULL OR p_action NOT IN ('update', 'delete')
       OR jsonb_typeof(p_before) IS DISTINCT FROM 'object'
       OR (p_action = 'update' AND (
           jsonb_typeof(p_after) IS DISTINCT FROM 'object'
           OR jsonb_typeof(p_after->'cartItems') IS DISTINCT FROM 'array'
           OR p_after->'date' IS DISTINCT FROM p_before->'date'
       )) OR (p_action = 'delete' AND p_after IS NOT NULL) THEN
        RETURN jsonb_build_object('success', false, 'message', 'بيانات حركة الفاتورة غير مكتملة.');
    END IF;

    PERFORM pg_advisory_xact_lock(hashtextextended(
        jsonb_build_array(p_manager, p_branch, p_task)::text, 0
    ));

    SELECT changes.envelope INTO receipt FROM sync_invoice_changes AS changes
    WHERE manager_id = p_manager AND branch_id = p_branch AND task_id = p_task;
    IF FOUND THEN
        IF receipt IS DISTINCT FROM envelope THEN
            RETURN jsonb_build_object('success', false, 'message', 'معرّف حركة الفاتورة مستخدم مسبقاً.');
        END IF;
        RETURN jsonb_build_object('success', true, 'invoice_id', p_id);
    END IF;

    SELECT data INTO current_invoice FROM public."CashInvoices" WHERE id = p_id FOR UPDATE;
    IF EXISTS (
        SELECT 1 FROM (VALUES (p_before), (p_after), (current_invoice)) AS snapshots(doc)
        WHERE doc IS NOT NULL AND (
            doc->>'id' IS DISTINCT FROM p_id OR
            doc->>'posManagerId' IS DISTINCT FROM p_manager OR
            doc->>'posId' IS DISTINCT FROM p_branch
        )
    ) THEN
        RETURN jsonb_build_object('success', false, 'message', 'حركة الفاتورة غير مطابقة للفرع.');
    END IF;

    -- A deletion always stands. An edit yields to a newer edit or a deletion here.
    IF p_action = 'update' AND current_invoice IS DISTINCT FROM p_before
       AND current_invoice IS DISTINCT FROM p_after THEN
        SELECT max(q.id) INTO own_edit FROM public.task_queue AS q
        WHERE q.m_id = p_manager AND q.p_id = p_branch
          AND q.collection = 'CashInvoices' AND q.doc_id = sync_change_cash_invoice.p_id;
        IF own_edit > p_task OR (current_invoice IS NULL AND (own_edit IS NOT NULL OR EXISTS (
            SELECT 1 FROM sync_invoice_changes AS changes
            WHERE changes.manager_id = p_manager AND changes.branch_id = p_branch
              AND changes.envelope->>'id' = p_id AND changes.envelope->>'action' = 'delete'
        ))) THEN
            INSERT INTO sync_invoice_changes VALUES (p_manager, p_branch, p_task, envelope);
            RETURN jsonb_build_object('success', true, 'invoice_id', p_id);
        END IF;
    END IF;

    IF p_action = 'delete' THEN
        -- Physical deletion mirrors the existing source action. Financial
        -- reversals are invoice updates, and must pass through update_invoice.
        DELETE FROM public."CashInvoices" WHERE id = p_id;
    ELSIF current_invoice IS NULL THEN
        -- The create never arrived. This change carries the whole invoice.
        outcome := sync_create_cash_invoice(p_after);
        IF outcome->>'success' IS DISTINCT FROM 'true' THEN
            RETURN outcome;
        END IF;
    ELSIF current_invoice IS DISTINCT FROM p_after THEN
        outcome := public.update_invoice(
            p_after, p_after->'cartItems',
            jsonb_build_object(
                'pointOfSaleId', p_branch, 'posManagerId', p_manager,
                'id', COALESCE(p_after->>'lastUpdateByUserId', p_after->>'userId'),
                'name', COALESCE(p_after->>'lastUpdateByUserName', p_after->>'userName'),
                'sessionId', p_after->>'sessionId'
            ), false, true
        );
        IF outcome->>'success' IS DISTINCT FROM 'true' THEN
            RAISE EXCEPTION 'Invoice update failed: %', COALESCE(outcome->>'error', outcome->>'message');
        END IF;
        UPDATE public."CashInvoices"
        SET data = p_after, updated_at = CURRENT_TIMESTAMP WHERE id = p_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Invoice update did not write the original invoice ID';
        END IF;
    END IF;

    INSERT INTO sync_invoice_changes VALUES (p_manager, p_branch, p_task, envelope);
    RETURN jsonb_build_object('success', true, 'invoice_id', p_id);
END;
$$;

REVOKE EXECUTE ON FUNCTION sync_change_cash_invoice(bigint,text,text,text,text,jsonb,jsonb) FROM PUBLIC;

-- An item missing here must not refuse a synced sale: keep the invoice, warn, and
-- skip only the stock of that item. Sales made here still require the item.
DO $patch$
DECLARE
    signature constant regprocedure :=
        'public.create_invoice(jsonb,jsonb,jsonb,boolean,boolean,boolean)'::regprocedure;
    ddl text := pg_get_functiondef(signature);
    lookup text;
    replacement text;
BEGIN
    IF strpos(ddl, 'sync_missing_item_v1') > 0 THEN
        RETURN;
    END IF;
    FOREACH lookup IN ARRAY ARRAY[
        'RAISE EXCEPTION ''Category not found: %'', v_category_id;',
        'RAISE EXCEPTION ''Parent category not found: %'', v_category_record.data->>''subItemId'';'
    ] LOOP
        IF array_length(string_to_array(ddl, lookup), 1) IS DISTINCT FROM 2 THEN
            RAISE EXCEPTION 'Unexpected create_invoice definition: %', lookup;
        END IF;
        replacement := 'IF p_from_sync THEN -- sync_missing_item_v1
                        v_alerts := v_alerts || jsonb_build_object(
                            ''name'', ''المادة '' || COALESCE(v_current_item->>''categoryName'', v_category_id)
                                || '' غير موجودة، ولم يُخصم مخزونها من فاتورة متزامنة'',
                            ''type'', ''3'', ''posId'', v_pos_id,
                            ''posManagerId'', v_pos_manager_id, ''date'', v_now + v_counter);
                        CONTINUE;
                    END IF;
                    ' || lookup;
        ddl := replace(ddl, lookup, replacement);
    END LOOP;
    EXECUTE ddl;
END
$patch$;
COMMIT;

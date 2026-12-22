BEGIN;
-- Magic POS database upgrade for an existing erp_system database.
-- Run as the database owner. The backend role must have access to the new
-- tables and functions. Update the FastAPI services separately.
SET LOCAL search_path TO public;


ALTER ROLE postgres
SET TIME ZONE 'Asia/Amman';

-- Table: public.QuantityAlarms

-- DROP TABLE IF EXISTS public."QuantityAlarms";

CREATE TABLE IF NOT EXISTS public."QuantityAlarms"
(
    id text COLLATE pg_catalog."default" NOT NULL,
    data jsonb,
    updated_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT "QuantityAlarms_pkey" PRIMARY KEY (id)
)

TABLESPACE pg_default;




-- Table: public.CategoryTransAction

-- DROP TABLE IF EXISTS public."CategoryTransAction";

CREATE TABLE IF NOT EXISTS public."CategoryTransAction"
(
    id text COLLATE pg_catalog."default" NOT NULL,
    data jsonb,
    updated_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT "CategoryTransAction_pkey" PRIMARY KEY (id)
)

TABLESPACE pg_default;



-- Table: public.CashInvoices

-- DROP TABLE IF EXISTS public."CashInvoices";

CREATE TABLE IF NOT EXISTS public."CashInvoices"
(
    id text COLLATE pg_catalog."default" NOT NULL,
    data jsonb,
    updated_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT "CashInvoices_pkey" PRIMARY KEY (id)
)

TABLESPACE pg_default;



-- Table: public.task_queue

-- DROP TABLE IF EXISTS public.task_queue;

CREATE TABLE IF NOT EXISTS public.task_queue
(
    id bigint NOT NULL,
    actiontype text COLLATE pg_catalog."default" NOT NULL,
    collection text COLLATE pg_catalog."default" NOT NULL,
    doc_id text COLLATE pg_catalog."default" NOT NULL,
    data jsonb,
    issynced boolean DEFAULT false,
    m_id text COLLATE pg_catalog."default",
    p_id text COLLATE pg_catalog."default",
    old_data jsonb,
    user_id text COLLATE pg_catalog."default",
    ip_address inet,
    createdat timestamp with time zone NOT NULL,
    CONSTRAINT task_queue_pkey PRIMARY KEY (id)
)

TABLESPACE pg_default;

-- Complete older HiveFire queue schemas without changing queued rows.
ALTER TABLE public.task_queue
    ADD COLUMN IF NOT EXISTS issynced boolean DEFAULT false,
    ADD COLUMN IF NOT EXISTS m_id text,
    ADD COLUMN IF NOT EXISTS p_id text,
    ADD COLUMN IF NOT EXISTS old_data jsonb,
    ADD COLUMN IF NOT EXISTS user_id text,
    ADD COLUMN IF NOT EXISTS ip_address inet;

CREATE INDEX IF NOT EXISTS idx_task_queue_branch_cursor
    ON public.task_queue (p_id, m_id, id);

-- Index: idx_task_queue_issynced

-- DROP INDEX IF EXISTS public.idx_task_queue_issynced;

CREATE INDEX IF NOT EXISTS idx_task_queue_issynced
    ON public.task_queue USING btree
    (issynced ASC NULLS LAST)
    TABLESPACE pg_default;
-- Index: idx_task_queue_old_data

-- DROP INDEX IF EXISTS public.idx_task_queue_old_data;

CREATE INDEX IF NOT EXISTS idx_task_queue_old_data
    ON public.task_queue USING gin
    (old_data)
    TABLESPACE pg_default;

-- Table: public.Categories

-- DROP TABLE IF EXISTS public."Categories";

CREATE TABLE IF NOT EXISTS public."Categories"
(
    id text COLLATE pg_catalog."default" NOT NULL,
    data jsonb,
    updated_at timestamp without time zone DEFAULT CURRENT_TIMESTAMP,
    CONSTRAINT "Categories_pkey" PRIMARY KEY (id)
)

TABLESPACE pg_default;






















-- FUNCTION: public.book_table(jsonb, text, jsonb, boolean)

-- DROP FUNCTION IF EXISTS public.book_table(jsonb, text, jsonb, boolean);

-- Collections required by the hall functions before HiveFire opens them.
CREATE TABLE IF NOT EXISTS public."Halls" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS public."POS_settings" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS public."TableLog" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

-- A history event and its hall update can share the same millisecond.
CREATE OR REPLACE FUNCTION public.queue_hall_table_change(
    queue_id bigint, table_id text, document jsonb, manager_id text, branch_id text
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
    -- The stored table includes any changes made by the service timer trigger.
    SELECT COALESCE(t.data, document) INTO document
    FROM public."HallsTables" AS t WHERE t.id = table_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cannot queue missing hall table %', table_id;
    END IF;

    LOOP
        INSERT INTO public.task_queue
            (id, actiontype, collection, doc_id, data, createdat, issynced, m_id, p_id)
        VALUES (queue_id, 'update', 'HallsTables', table_id, document,
                CURRENT_TIMESTAMP, false,
                COALESCE(NULLIF(document->>'posManagerId', ''), manager_id),
                COALESCE(NULLIF(document->>'posId', ''), branch_id))
        ON CONFLICT (id) DO NOTHING;
        EXIT WHEN FOUND;
        queue_id := queue_id + 1;
    END LOOP;
END;
$$;

CREATE OR REPLACE FUNCTION public.book_table(
	p_table_data jsonb,
	p_hall_id text,
	p_user_info jsonb,
	p_update_counts boolean DEFAULT true)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_queue_id BIGINT;
    v_table_id TEXT;
    v_table_data JSONB;
    v_hall_data JSONB;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_pos_settings_data JSONB;
    v_current_book_count INT;
    v_current_order_no INT;
    v_counter INT := 0;
    v_alerts JSONB := '[]'::JSONB;
    v_old_table JSONB;
    v_new_table JSONB;
    v_log_id TEXT;
	v_uid TEXT;
	v_uname TEXT;
	v_udate BIGINT;
BEGIN
    -- استخراج البيانات
    v_table_id := p_table_data->>'id';
    v_pos_id := p_user_info->>'posId';
    v_pos_manager_id := p_user_info->>'posManagerId';
    v_user_id := p_user_info->>'userId';
    v_user_name := p_user_info->>'userName';

    v_uid := p_table_data->>'uid';
	v_uname := p_table_data->>'uname';
	v_udate := p_table_data->>'udate';
    -- جلب بيانات الطاولة الحالية
    SELECT data INTO v_old_table
    FROM "HallsTables"
    WHERE id = v_table_id FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object('success', false, 'error', 'Table not found', 'message', 'الطاولة غير موجودة');
    END IF;

    -- التحقق من أن الطاولة فارغة
    IF (v_old_table->>'available')::boolean = false THEN
        RETURN jsonb_build_object('success', false, 'error', 'Table already booked', 'message', 'الطاولة محجوزة مسبقاً');
    END IF;

    -- جلب القاعة
    SELECT data INTO v_hall_data
    FROM "Halls"
    WHERE id = p_hall_id;

    IF v_hall_data IS NULL OR v_old_table->>'hallId' IS DISTINCT FROM p_hall_id THEN
        RETURN jsonb_build_object('success', false, 'message', 'الطاولة غير تابعة للصالة');
    END IF;

    BEGIN

        -- تحديث أرقام الحجوزات والطلبات
        IF p_update_counts THEN
            SELECT data INTO v_pos_settings_data
            FROM "POS_settings"
            WHERE id = v_pos_id FOR UPDATE;

            IF NOT FOUND THEN
                v_pos_settings_data := jsonb_build_object(
                    'posId', v_pos_id,
                    'posManagerId', v_pos_manager_id,
                    'hallBookCount', 0,
                    'orderNo', 0,
                    'invoiceCount', 0
                );
                INSERT INTO "POS_settings" (id, data) VALUES (v_pos_id, v_pos_settings_data);
            END IF;

            -- زيادة عدد الحجوزات
            v_current_book_count := COALESCE((v_pos_settings_data->>'hallBookCount')::INT, 0) + 1;
            v_pos_settings_data := jsonb_set(v_pos_settings_data, '{hallBookCount}', to_jsonb(v_current_book_count));

            -- زيادة رقم الطلب
            v_current_order_no := COALESCE((v_pos_settings_data->>'orderNo')::INT, 0) + 1;
            v_pos_settings_data := jsonb_set(v_pos_settings_data, '{orderNo}', to_jsonb(v_current_order_no));

            UPDATE "POS_settings" SET data = v_pos_settings_data, updated_at = NOW() WHERE id = v_pos_id;
        END IF;

        -- بناء بيانات الطاولة الجديدة
        v_new_table := jsonb_build_object(
            'id', v_table_id,
            'name', p_table_data->>'name',
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', p_hall_id,
            'hallName', COALESCE(v_hall_data->>'name', ''),
            'available', false,
            'printedBill', false,
            'isSync', false,
            'bookedByUserId', v_user_id,
            'bookedByUserName', v_user_name,
            'note', COALESCE(p_table_data->>'note', ''),
            'bookFrom', v_now,
            'bookTo', 0,
            'billNo', 0,
            'bookCount', COALESCE(v_current_book_count, 0),
            'discount', COALESCE((p_table_data->>'discount')::NUMERIC, 0),
            'discountPercent', COALESCE((p_table_data->>'discountPercent')::BOOLEAN, false),
            'invItems', COALESCE(p_table_data->'invItems', '[]'::JSONB),
            'deletedInvItems', '[]'::JSONB,
            'allDeletedInvItems', '[]'::JSONB,
			'uid',v_uid ,
			'uname',v_uname ,
			'udate',v_udate
        );

        -- Allocate after taking the business row locks, before the table
        -- update can enqueue service history in this same transaction.
        v_queue_id := public.warehouse_next_queue_id(
            (EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::BIGINT);

        -- تحديث الطاولة
        UPDATE "HallsTables"
        SET data = v_new_table,
            updated_at = NOW()
        WHERE id = v_table_id;

        -- تسجيل Log
        v_counter := v_counter + 1;
        v_log_id := v_table_id || '_B_' || v_now;

        INSERT INTO "TableLog" (id, data)
        VALUES (
            v_log_id,
            jsonb_build_object(
                'id', v_log_id,
                'posId', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'tableId', v_table_id,
                'tableName', p_table_data->>'name',
                'hallId', p_hall_id,
                'hallName', COALESCE(v_hall_data->>'name', ''),
                'billNo', 0,
                'orderNo', COALESCE(v_current_order_no, 0),
                'bookCount', COALESCE(v_current_book_count, 0),
                'date', v_now,
                'type', '1',
                'transByUserId', v_user_id,
                'transByUserName', v_user_name,
                'hallBefore', v_old_table,
                'hallAfter', v_new_table
            )
        );

        -- إضافة إلى task_queue للمزامنة
        PERFORM public.queue_hall_table_change(v_queue_id, v_table_id, v_new_table, v_pos_manager_id, v_pos_id);

        RETURN jsonb_build_object(
            'success', true,
            'table_id', v_table_id,
            'alerts', v_alerts,
            'message', 'تم حجز الطاولة بنجاح'
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء حجز الطاولة'
        );
    END;
END;
$BODY$;



-- FUNCTION: public.calculate_weighted_price(jsonb)

-- DROP FUNCTION IF EXISTS public.calculate_weighted_price(jsonb);

CREATE OR REPLACE FUNCTION public.calculate_weighted_price(
	p_entry_vouchers jsonb)
    RETURNS numeric
    LANGUAGE 'plpgsql'
    COST 100
    IMMUTABLE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_total_price NUMERIC := 0;
    v_total_quantity NUMERIC := 0;
    v_voucher JSONB;
    v_entries JSONB;
    v_count NUMERIC;
    v_price NUMERIC;
BEGIN
    v_entries := CASE
        WHEN jsonb_typeof(p_entry_vouchers) = 'array' THEN p_entry_vouchers
        WHEN jsonb_typeof(p_entry_vouchers) = 'object' THEN jsonb_build_array(p_entry_vouchers)
        ELSE '[]'::JSONB
    END;

    FOR v_voucher IN SELECT value FROM jsonb_array_elements(v_entries)
    LOOP
        v_count := (v_voucher->>'count')::NUMERIC;
        v_price := (v_voucher->>'price')::NUMERIC;

        IF v_count > 0 THEN
            v_total_price := v_total_price + (v_count * v_price);
            v_total_quantity := v_total_quantity + v_count;
        END IF;
    END LOOP;

    IF v_total_quantity > 0 THEN
        RETURN v_total_price / v_total_quantity;
    END IF;

    RETURN 0;
END;
$BODY$;


-- FUNCTION: public.cancel_reservation(text, text, jsonb)

-- DROP FUNCTION IF EXISTS public.cancel_reservation(text, text, jsonb);

CREATE OR REPLACE FUNCTION public.cancel_reservation(
	p_table_id text,
	p_hall_id text,
	p_user_info jsonb)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_session_id TEXT;
    v_table_data JSONB;
    v_hall_data JSONB;
    v_new_table JSONB;
    v_invoice_result JSONB;
    v_invoice_data JSONB;
    v_items_array JSONB;
    v_log_id TEXT;
    v_alerts JSONB := '[]'::JSONB;
    v_book_count INT;
    v_counter INT := 0;
BEGIN

    -- =====================================================
    -- 2. جلب بيانات الطاولة
    -- =====================================================
    SELECT data INTO v_table_data
    FROM "HallsTables"
    WHERE id = p_table_id FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Table not found',
            'message', 'الطاولة غير موجودة'
        );
    END IF;
    -- =====================================================
    -- 1. استخراج بيانات المستخدم
    -- =====================================================
    v_pos_id := v_table_data->>'posId';
    v_pos_manager_id := v_table_data->>'posManagerId';
    v_user_id := p_user_info->>'id';
    v_user_name := p_user_info->>'name';
    v_session_id := p_user_info->>'sessionId';


    -- التحقق من أن الطاولة محجوزة
    IF (v_table_data->>'available')::boolean = true THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Table is not booked',
            'message', 'الطاولة غير محجوزة'
        );
    END IF;

    -- حفظ رقم الحجز قبل التعديل
    v_book_count := COALESCE((v_table_data->>'bookCount')::INT, 0);

    -- =====================================================
    -- 3. جلب القاعة
    -- =====================================================
    SELECT data INTO v_hall_data
    FROM "Halls"
    WHERE id = p_hall_id;

    -- =====================================================
    -- 4. بدء الترانزاكشن
    -- =====================================================
    BEGIN

        -- بناء فاتورة الإلغاء
        v_items_array := COALESCE(v_table_data->'invItems', '[]'::JSONB);

        v_invoice_data := jsonb_build_object(
            'type', '3',
            'paymentType', '1',
            'sessionId', v_session_id,
            'userName', v_user_name,
            'userId', v_user_id,
			'lastUpdateByUserName',v_user_name ,
			'lastUpdateByUserId', v_user_id,
            'note', 'الغاء حجز طاولة ' || COALESCE(v_table_data->>'name', '') || ' في ' || COALESCE(v_hall_data->>'name', ''),
            'hallId', p_hall_id,
            'hallName', COALESCE(v_hall_data->>'name', ''),
            'tableId', p_table_id,
            'tableName', COALESCE(v_table_data->>'name', ''),
            'discountAmount', COALESCE((v_table_data->>'discount')::NUMERIC, 0),
            'isDisPercent', COALESCE((v_table_data->>'discountPercent')::BOOLEAN, false),
            'cartItems', v_items_array
        );

        -- إنشاء فاتورة الإلغاء باستخدام create_invoice
        SELECT create_invoice(
            v_invoice_data,
            v_items_array,
            p_user_info,
            true
        ) INTO v_invoice_result;

        IF (v_invoice_result->>'success')::boolean != true THEN
            RETURN jsonb_build_object(
                'success', false,
                'error', v_invoice_result->>'error',
                'message', 'فشل إنشاء فاتورة الإلغاء'
            );
        END IF;

        -- =====================================================
        -- 5. تفريغ الطاولة
        -- =====================================================
        v_new_table := jsonb_build_object(
            'id', p_table_id,
            'name', v_table_data->>'name',
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', p_hall_id,
            'hallName', v_hall_data->>'name',
            'available', true,
            'printedBill', false,
            'isSync', false,
            'bookedByUserId', '',
            'bookedByUserName', '',
            'note', '',
            'bookFrom', 0,
            'bookTo', 0,
            'billNo', 0,
            'bookCount', 0,
            'discount', 0,
            'discountPercent', false,
            'invItems', '[]'::JSONB,
            'deletedInvItems', '[]'::JSONB,
            'allDeletedInvItems', '[]'::JSONB
        );

        UPDATE "HallsTables"
        SET data = v_new_table,
            updated_at = NOW()
        WHERE id = p_table_id;

        -- =====================================================
        -- 6. تسجيل Log (type 2 - إنهاء حجز)
        -- =====================================================
        v_counter := v_counter + 1;
        v_log_id := p_table_id || '_CE_' || v_now || '_' || v_counter;

        INSERT INTO "TableLog" (id, data)
        VALUES (
            v_log_id,
            jsonb_build_object(
                'id', v_log_id,
                'posId', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'tableId', p_table_id,
                'tableName', v_table_data->>'name',
                'hallId', p_hall_id,
                'hallName', v_hall_data->>'name',
                'invoiceId', v_invoice_result->>'invoice_id',
                'billNo', 0,
                'orderNo', 0,
                'bookCount', v_book_count,
                'date', v_now,
                'type', '2',
                'transByUserId', v_user_id,
                'transByUserName', v_user_name,
                'hallBefore', v_table_data,
                'hallAfter', v_new_table
            )
        );

        -- =====================================================
        -- 7. إضافة إلى task_queue للمزامنة (استخدم v_now + v_counter)
        -- =====================================================
        v_counter := v_counter + 1;

        PERFORM public.queue_hall_table_change(v_now + v_counter, p_table_id, v_new_table, v_pos_manager_id, v_pos_id);

        -- =====================================================
        -- 8. إرجاع النتيجة
        -- =====================================================
        RETURN jsonb_build_object(
            'success', true,
            'table_id', p_table_id,
            'invoice_id', v_invoice_result->>'invoice_id',
            'book_count', v_book_count,
            'alerts', v_alerts,
            'message', 'تم إنهاء الحجز بنجاح'
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء إنهاء الحجز'
        );
    END;
END;
$BODY$;




-- =====================================================
-- FUNCTION: public.create_invoice(jsonb, jsonb, jsonb, boolean, boolean, boolean)
-- النسخة المدمجة مع flatten_production_equation
-- =====================================================

-- DROP FUNCTION IF EXISTS public.create_invoice(jsonb, jsonb, jsonb, boolean, boolean, boolean);

CREATE OR REPLACE FUNCTION public.create_invoice(
	p_invoice_data jsonb,
	p_items_data jsonb,
	p_user_info jsonb,
	p_update_bill_no boolean DEFAULT true,
	p_manage_inventory boolean DEFAULT true,
	p_from_sync boolean DEFAULT false)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_queue_id BIGINT;
      v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
        v_invoice_id TEXT := COALESCE(
        NULLIF(p_invoice_data->>'id', ''),
        v_now::TEXT
    );
    v_invoice_type TEXT;
    v_payment_type TEXT;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_session_id TEXT;
    v_current_invoice_count INT;
	v_current_order_count INT;
    v_items_array JSONB;
    v_item_record RECORD;
    v_comp_record RECORD;
    v_current_item JSONB;
    v_current_comp JSONB;
    v_category_record RECORD;
    v_category_id TEXT;
    v_quantity_change NUMERIC;
    v_actual_quantity NUMERIC;
    v_package_items_quantity NUMERIC;
    v_quantity_before NUMERIC;
    v_quantity_after NUMERIC;
    v_trans_from TEXT;
    v_trans_type TEXT;
    v_entry_vouchers JSONB;
    v_new_entry_vouchers JSONB;
    v_purchase_price NUMERIC;
    v_last_purchase_price NUMERIC;
    v_alerts JSONB := '[]'::JSONB;
    v_alert_item RECORD;
    v_has_alarm BOOLEAN;
    v_expire_date BIGINT;
    v_pos_settings_data JSONB;
    v_counter INT := 0;
    v_category_name TEXT;
	v_uid TEXT;
	v_uname TEXT;
	v_udate BIGINT;

BEGIN
    v_invoice_type := p_invoice_data->>'type';
    v_payment_type := p_invoice_data->>'paymentType';
    v_pos_id := p_user_info->>'pointOfSaleId';
    v_pos_manager_id := p_user_info->>'posManagerId';
    v_user_id := p_user_info->>'id';
    v_user_name := p_user_info->>'name';
	v_session_id:= p_invoice_data ->> 'sessionId';
    v_uid := p_invoice_data->>'uid';
	v_uname := p_invoice_data->>'uname';
	v_udate := p_invoice_data->>'udate';

    IF v_invoice_type = '11' THEN
        v_trans_from := '2';
        v_trans_type := '1';
    ELSIF v_invoice_type IN ('2', '3') THEN
        v_trans_from := NULL;
        v_trans_type := NULL;
    ELSE
        v_trans_from := '4';
        v_trans_type := '2';
    END IF;

    v_items_array := p_items_data;

    BEGIN

-- =====================================================
-- الحصول على الأرقام الحالية (بدون زيادة)
-- =====================================================

IF p_update_bill_no THEN
    IF v_invoice_type NOT IN ('3') THEN

        SELECT data INTO v_pos_settings_data
        FROM "POS_settings"
        WHERE id = v_pos_id;

        IF NOT FOUND THEN
            v_pos_settings_data := jsonb_build_object(
                'id', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'invoiceCount', 0,
                'orderNo', 0
            );
            INSERT INTO "POS_settings" (id, data) VALUES (v_pos_id, v_pos_settings_data);
        END IF;

        -- نأخذ الأرقام الحالية (بدون زيادة)
        v_current_order_count := COALESCE((v_pos_settings_data->>'orderNo')::INT, 0);

        IF v_invoice_type NOT IN ('3', '5', '10') AND COALESCE(v_payment_type, '') NOT IN ('2', '3', '6') THEN
            v_current_invoice_count := COALESCE((v_pos_settings_data->>'invoiceCount')::INT, 0);
        ELSE
            v_current_invoice_count := 0;
        END IF;

    END IF;
else
v_current_invoice_count:=p_invoice_data->>'billNo';

END IF;

        RAISE NOTICE 'RAW: %', p_invoice_data;

        p_invoice_data := jsonb_build_object(
            'id', v_invoice_id,
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'userId', v_user_id,
            'userName', v_user_name,
            'sessionId', v_session_id,
            'date', v_now,
            'lastUpdateDate', v_now,
            'lastUpdateByUserId', v_user_id,
            'lastUpdateByUserName', v_user_name,
		    'billNo', CASE
		        WHEN v_invoice_type IN ('3', '5', '10') THEN 0
		        ELSE v_current_invoice_count
		    END,
		    'orderNo', CASE
		        WHEN v_invoice_type = '3' THEN 0
		        ELSE v_current_order_count
		    END,
			'tawasiDate', COALESCE((p_invoice_data->>'tawasiDate')::NUMERIC, 0),
			'isSync', COALESCE((p_invoice_data->>'isSync')::BOOLEAN, false),
			'takeawayNote', p_invoice_data->>'takeawayNote',
            'type', v_invoice_type,
            'paymentType', v_payment_type,
            'customerName', p_invoice_data->>'customerName',
			'customerAddress', p_invoice_data->>'customerAddress',
			'customerPhone', p_invoice_data->>'customerPhone',
            'customerId', p_invoice_data->>'customerId',
            'note', p_invoice_data->>'note',
            'discountAmount', COALESCE((p_invoice_data->>'discountAmount')::NUMERIC, 0),
			'customerPayment', COALESCE((p_invoice_data->>'customerPayment')::NUMERIC, 0),
            'isDisPercent', COALESCE((p_invoice_data->>'isDisPercent')::BOOLEAN, false),
            'deliveryAmount', COALESCE((p_invoice_data->>'deliveryAmount')::NUMERIC, 0),
            'paymentAmount', COALESCE((p_invoice_data->>'paymentAmount')::NUMERIC, 0),
            'tableServiceAmount', COALESCE((p_invoice_data->>'tableServiceAmount')::NUMERIC, 0),
			'deliveryMethodAmount', COALESCE((p_invoice_data->>'deliveryMethodAmount')::NUMERIC, 0),
            'deliveryMethodIsPercent', COALESCE((p_invoice_data->>'deliveryMethodIsPercent')::BOOLEAN, false),
			'cartItems', v_items_array,
			'hallId', COALESCE(p_invoice_data->>'hallId', ''),
            'hallName', COALESCE(p_invoice_data->>'hallName', ''),
            'tableId', COALESCE(p_invoice_data->>'tableId', ''),
            'tableName', COALESCE(p_invoice_data->>'tableName', ''),
			'talabatCareemCode', COALESCE(p_invoice_data->>'talabatCareemCode', ''),
            'deliveryMethodName', COALESCE(p_invoice_data->>'deliveryMethodName', ''),
            'deliveryMethodId', COALESCE(p_invoice_data->>'deliveryMethodId', ''),

			'exchangeTransactionNo', COALESCE(p_invoice_data->>'exchangeTransactionNo', ''),

			'uid',v_uid ,
			'uname',v_uname ,
			'udate',v_udate
        );

        INSERT INTO "CashInvoices" (id, data)
        VALUES (v_invoice_id, p_invoice_data)
        ON CONFLICT (id) DO UPDATE
        SET data = EXCLUDED.data, updated_at = NOW();

-- =====================================================
-- بعد نجاح إدخال الفاتورة، نقوم بزيادة الأرقام
-- =====================================================

IF p_update_bill_no THEN
    IF v_invoice_type NOT IN ('3') THEN

        -- زيادة رقم الطلب
        v_pos_settings_data := jsonb_set(v_pos_settings_data, '{orderNo}', to_jsonb(v_current_order_count + 1));

        -- زيادة رقم الفاتورة إذا لزم الأمر
        IF v_invoice_type NOT IN ('3', '5', '10') AND COALESCE(v_payment_type, '') NOT IN ('2', '3', '6') THEN
            v_pos_settings_data := jsonb_set(v_pos_settings_data, '{invoiceCount}', to_jsonb(v_current_invoice_count + 1));
        END IF;

        UPDATE "POS_settings" SET data = v_pos_settings_data, updated_at = NOW() WHERE id = v_pos_id;

    END IF;
END IF;

-- =====================================================
-- معالجة المخزون
-- =====================================================

        IF p_manage_inventory THEN

        IF v_trans_from IS NOT NULL AND jsonb_array_length(v_items_array) > 0 THEN

            FOR v_item_record IN SELECT *
			FROM jsonb_array_elements(v_items_array) AS item
            WHERE NULLIF(item.value ->> 'categoryId', '') IS NOT NULL
            LOOP
                v_counter := v_counter + 1;
                v_current_item := v_item_record.value;
                v_quantity_change := (v_current_item->>'quantity')::NUMERIC;
                v_category_id := v_current_item->>'categoryId';

                SELECT data INTO v_category_record
                FROM "Categories"
                WHERE id = v_category_id;

                IF NOT FOUND THEN
                    RAISE EXCEPTION 'Category not found: %', v_category_id;
                END IF;

                -- حساب الكمية الفعلية للخصم (معالجة الباكيج)
                v_actual_quantity := v_quantity_change;
                IF (v_current_item->>'isPackage')::BOOLEAN = true THEN
                    v_package_items_quantity := COALESCE((v_category_record.data->>'packageItemsQuantity')::NUMERIC, 1);
                    v_actual_quantity := v_quantity_change * v_package_items_quantity;
                END IF;

                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);
                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                v_quantity_before := COALESCE(
											    (
											        SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
											        FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))
											    ),
											    0
											);

                CASE v_category_record.data->>'categoryType'

                    WHEN '3' THEN
                        v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                        v_new_entry_vouchers := update_entry_vouchers(
                            v_entry_vouchers,
                            v_actual_quantity,
                            v_trans_type,
                            COALESCE(v_last_purchase_price, 0)::TEXT
                        );
                        v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                        IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                            v_purchase_price := v_last_purchase_price;
                            v_alerts := v_alerts || jsonb_build_object(
                                'name', '⚠️ تم بيع كمية أكبر من المتوفر من مادة: ' || v_category_name,
                                'type', '4',
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'date', v_now + v_counter
                            );
                        END IF;

                        UPDATE "Categories"
                        SET data = jsonb_set(
                            jsonb_set(
                                v_category_record.data,
                                '{entryVouchers}',
                                v_new_entry_vouchers
                            ),
                            '{purchasePrice}',
                            to_jsonb(v_purchase_price)
                        ),
                        updated_at = NOW()
                        WHERE id = v_category_id;

                        v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                        INSERT INTO "CategoryTransAction" (id, data)
                        VALUES (
                            v_invoice_id || '_' || v_counter,
                            jsonb_build_object(
                                'id', v_invoice_id || '_' || v_counter,
                                'categoryId', v_category_id,
                                'categoryName', v_category_name,
                                'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                'userId', v_user_id,
                                'userName', v_user_name,
                                'sessionId', v_session_id,
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'transType', v_trans_type,
                                'transFrom', v_trans_from,
                                'date', v_now + v_counter,
                                'quantityBefore', v_quantity_before,
                                'quantityAfter', v_quantity_after
                            )
                        );

                        v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                        IF v_has_alarm THEN
                            IF v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'كمية ' || v_category_name || ' منخفضة',
                                    'type', '1',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_counter
                                );
                            END IF;

                            v_expire_date := get_first_expire_date(v_new_entry_vouchers);
                            IF v_expire_date > 0 AND v_expire_date < (v_now + 1209600000) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'المادة ' || v_category_name || ' اقتربت صلاحيتها',
                                    'type', '2',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_counter
                                );
                            END IF;
                        END IF;

                    WHEN '4' THEN
                        SELECT data INTO v_category_record
                        FROM "Categories"
                        WHERE id = v_category_record.data->>'subItemId';

                        IF NOT FOUND THEN
                            RAISE EXCEPTION 'Parent category not found: %', v_category_record.data->>'subItemId';
                        END IF;

                        v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                v_quantity_before := COALESCE(
											    (
											        SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
											        FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))
											    ),
											    0
											);
                        v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                        v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                        v_new_entry_vouchers := update_entry_vouchers(
                            v_entry_vouchers,
                            v_actual_quantity,
                            v_trans_type,
                            v_current_item->>'price'
                        );
                        v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                        IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                            v_purchase_price := v_last_purchase_price;
                            v_alerts := v_alerts || jsonb_build_object(
                                'name', '⚠️ تم بيع كمية أكبر من المتوفر من مادة: ' || v_category_name,
                                'type', '4',
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'date', v_now + v_counter
                            );
                        END IF;

                        UPDATE "Categories"
                        SET data = jsonb_set(
                            jsonb_set(
                                v_category_record.data,
                                '{entryVouchers}',
                                v_new_entry_vouchers
                            ),
                            '{purchasePrice}',
                            to_jsonb(v_purchase_price)
                        ),
                        updated_at = NOW()
                        WHERE id = v_category_record.data->>'id';

                        v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                        INSERT INTO "CategoryTransAction" (id, data)
                        VALUES (
                            v_invoice_id || '_' || v_counter,
                            jsonb_build_object(
                                'id', v_invoice_id || '_' || v_counter,
                                'categoryId', v_category_record.data->>'id',
                                'categoryName', v_category_name,
                                'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                'userId', v_user_id,
                                'userName', v_user_name,
                                'sessionId', v_session_id,
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'transType', v_trans_type,
                                'transFrom', v_trans_from,
                                'date', v_now + v_counter,
                                'quantityBefore', v_quantity_before,
                                'quantityAfter', v_quantity_after
                            )
                        );

                        v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                        IF v_has_alarm THEN
                            IF v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'كمية ' || v_category_name || ' منخفضة',
                                    'type', '1',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_counter
                                );
                            END IF;

                            v_expire_date := get_first_expire_date(v_new_entry_vouchers);
                            IF v_expire_date > 0 AND v_expire_date < (v_now + 1209600000) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'المادة ' || v_category_name || ' اقتربت صلاحيتها',
                                    'type', '2',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_counter
                                );
                            END IF;
                        END IF;

                    WHEN '5' THEN
                        -- =====================================================
                        -- 🔧 التعديل الوحيد: تفكيك معادلة الإنتاج (recursive)
                        -- مع تجاهل الأخطاء وإصدار تنبيهات فقط (لا توقف)
                        -- =====================================================
                        FOR v_comp_record IN
                            SELECT * FROM jsonb_array_elements(
                                flatten_production_equation(
                                    v_category_id,
                                    (v_current_item->>'quantity')::NUMERIC,
                                    v_pos_id,
                                    v_pos_manager_id,
                                    v_invoice_id
                                )
                            )
                        LOOP
                            v_counter := v_counter + 1;
                            v_current_comp := v_comp_record.value;
                            v_category_id := v_current_comp->>'categoryId';

                            SELECT data INTO v_category_record
                            FROM "Categories"
                            WHERE id = v_category_id;

                            IF NOT FOUND THEN
                                RAISE NOTICE '⚠️ Production component not found: %, skipping', v_category_id;
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'مكون الإنتاج ' || v_category_id || ' غير موجود في النظام',
                                    'type', '3',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_counter
                                );
                                CONTINUE;
                            END IF;

                            v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                            -- 🔧 الكمية صارت جاهزة من الدالة المساعدة (لا ضرب إضافي)
                            v_quantity_change := (v_current_comp->>'count')::NUMERIC;
                            v_quantity_before := COALESCE(
											    (
											        SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
											        FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))
											    ),
											    0
											);
                            v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_quantity_change,
                                v_trans_type,
                                v_current_comp->>'purchasePrice'
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', '⚠️ تم بيع كمية أكبر من المتوفر من مادة: ' || v_category_name,
                                    'type', '4',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_counter
                                );
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_id;

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_' || v_counter,
                                jsonb_build_object(
                                    'id', v_invoice_id || '_' || v_counter,
                                    'categoryId', v_category_id,
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', v_trans_type,
                                    'transFrom', v_trans_from,
                                    'date', v_now + v_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after
                                )
                            );

                            v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                            IF v_has_alarm THEN
                                IF v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                                    v_alerts := v_alerts || jsonb_build_object(
                                        'name', 'كمية ' || v_category_name || ' منخفضة',
                                        'type', '1',
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'date', v_now + v_counter
                                    );
                                END IF;

                                v_expire_date := get_first_expire_date(v_new_entry_vouchers);
                                IF v_expire_date > 0 AND v_expire_date < (v_now + 1209600000) THEN
                                    v_alerts := v_alerts || jsonb_build_object(
                                        'name', 'المادة ' || v_category_name || ' اقتربت صلاحيتها',
                                        'type', '2',
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'date', v_now + v_counter
                                    );
                                END IF;
                            END IF;
                        END LOOP;

                    ELSE
                        RAISE NOTICE 'Skipping category type: %', v_category_record.data->>'categoryType';
                END CASE;

            END LOOP;
        END IF;

        END IF; -- نهاية شرط p_manage_inventory

        FOR v_alert_item IN SELECT value FROM jsonb_array_elements(v_alerts)
        LOOP
            v_counter := v_counter + 1;
            INSERT INTO "QuantityAlarms" (id, data)
            VALUES (
                v_invoice_id || '_' || v_counter,
                jsonb_build_object(
                    'id', v_invoice_id || '_' || v_counter,
                    'name', v_alert_item.value->>'name',
                    'type', v_alert_item.value->>'type',
                    'posId', v_alert_item.value->>'posId',
                    'posManagerId', v_alert_item.value->>'posManagerId',
                    'date', v_alert_item.value->>'date'
                )
            );
        END LOOP;

        IF NOT p_from_sync THEN
            v_queue_id := public.warehouse_next_queue_id(
                (EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint
            );
            LOOP
                INSERT INTO "task_queue" (id, actiontype, collection, doc_id, data, createdat, issynced, m_id, p_id)
                VALUES (v_queue_id, 'set', 'CashInvoices', v_invoice_id, p_invoice_data, NOW(), FALSE,
                        v_pos_manager_id, v_pos_id)
                ON CONFLICT (id) DO NOTHING;
                EXIT WHEN FOUND;
                v_queue_id := v_queue_id + 1;
            END LOOP;
        END IF;

        RETURN jsonb_build_object(
            'success', TRUE,
            'invoice_id', v_invoice_id,
            'alerts', v_alerts,
            'message', 'تم إنشاء الفاتورة بنجاح'
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', FALSE,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء إنشاء الفاتورة'
        );
    END;

END;
$BODY$;




CREATE OR REPLACE FUNCTION public.flatten_production_equation(
    p_category_id TEXT,
    p_multiplier NUMERIC,
    p_pos_id TEXT DEFAULT '',
    p_pos_manager_id TEXT DEFAULT '',
    p_invoice_id TEXT DEFAULT '',
    p_visited JSONB DEFAULT '[]'::JSONB,
    p_depth INT DEFAULT 0
)
RETURNS JSONB
LANGUAGE 'plpgsql'
COST 100
VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_category_data JSONB;
    v_equation JSONB;
    v_result JSONB := '[]'::JSONB;
    v_comp RECORD;
    v_comp_id TEXT;
    v_comp_type TEXT;
    v_comp_count NUMERIC;
    v_comp_price TEXT;
    v_total_count NUMERIC;
    v_sub JSONB;
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_alert_id TEXT;
BEGIN
    -- ============================================
    -- حماية من العمق الزائد → تنبيه فقط، لا توقف
    -- ============================================
    IF p_depth > 20 THEN
        v_alert_id := p_invoice_id || '_deep_' || p_category_id;
        INSERT INTO "QuantityAlarms" (id, data)
        VALUES (
            v_alert_id,
            jsonb_build_object(
                'id', v_alert_id,
                'name', '⚠️ معادلة إنتاج عميقة جداً (>20) للمادة: ' || p_category_id || ' — تم تجاهلها',
                'type', '3',
                'posId', p_pos_id,
                'posManagerId', p_pos_manager_id,
                'date', v_now
            )
        ) ON CONFLICT (id) DO NOTHING;
        RETURN v_result;  -- ترجع فارغة، الفاتورة تكمل
    END IF;

    -- ============================================
    -- حماية من الحلقة الدائرية → تنبيه فقط
    -- ============================================
    IF p_visited ? p_category_id THEN
        v_alert_id := p_invoice_id || '_circ_' || p_category_id;
        INSERT INTO "QuantityAlarms" (id, data)
        VALUES (
            v_alert_id,
            jsonb_build_object(
                'id', v_alert_id,
                'name', '⚠️ حلقة دائرية في معادلة إنتاج المادة: ' || p_category_id || ' — تم تجاهلها',
                'type', '3',
                'posId', p_pos_id,
                'posManagerId', p_pos_manager_id,
                'date', v_now
            )
        ) ON CONFLICT (id) DO NOTHING;
        RETURN v_result;
    END IF;
    p_visited := p_visited || to_jsonb(p_category_id);

    -- ============================================
    -- جلب المادة (بدون RAISE)
    -- ============================================
    SELECT data INTO v_category_data FROM "Categories" WHERE id = p_category_id;
    IF NOT FOUND THEN
        v_alert_id := p_invoice_id || '_nf_' || p_category_id;
        INSERT INTO "QuantityAlarms" (id, data)
        VALUES (
            v_alert_id,
            jsonb_build_object(
                'id', v_alert_id,
                'name', '⚠️ مادة غير موجودة في معادلة الإنتاج: ' || p_category_id || ' — تم تجاهلها',
                'type', '3',
                'posId', p_pos_id,
                'posManagerId', p_pos_manager_id,
                'date', v_now
            )
        ) ON CONFLICT (id) DO NOTHING;
        RETURN v_result;
    END IF;

    v_equation := COALESCE(v_category_data->'productionEquation', '[]'::JSONB);
    IF jsonb_typeof(v_equation) <> 'array' THEN
        RETURN v_result;
    END IF;

    -- ============================================
    -- المرور على المكونات
    -- ============================================
    FOR v_comp IN SELECT * FROM jsonb_array_elements(v_equation)
    LOOP
        v_comp_id := v_comp.value->>'categoryId';
        CONTINUE WHEN v_comp_id IS NULL OR v_comp_id = '';

        v_comp_count := COALESCE((v_comp.value->>'count')::NUMERIC, 0);
        CONTINUE WHEN v_comp_count <= 0;

        v_comp_price := COALESCE(v_comp.value->>'purchasePrice', '');
        v_total_count := v_comp_count * p_multiplier;

        SELECT data->>'categoryType' INTO v_comp_type
        FROM "Categories" WHERE id = v_comp_id;

        -- مكوّن غير موجود → تنبيه فقط
        IF v_comp_type IS NULL THEN
            v_alert_id := p_invoice_id || '_cnf_' || v_comp_id;
            INSERT INTO "QuantityAlarms" (id, data)
            VALUES (
                v_alert_id,
                jsonb_build_object(
                    'id', v_alert_id,
                    'name', '⚠️ مكون إنتاج غير موجود: ' || v_comp_id || ' — تم تجاهله',
                    'type', '3',
                    'posId', p_pos_id,
                    'posManagerId', p_pos_manager_id,
                    'date', v_now
                )
            ) ON CONFLICT (id) DO NOTHING;
            CONTINUE;
        END IF;

        IF v_comp_type = '5' THEN
            -- وصفة داخل وصفة → تفكيك recursive
            v_sub := flatten_production_equation(
                v_comp_id,
                v_total_count,
                p_pos_id,
                p_pos_manager_id,
                p_invoice_id,
                p_visited,
                p_depth + 1
            );
            v_result := v_result || v_sub;
        ELSE
            -- مادة خام (3) أو تابعة (4) → تُضاف كما هي
            v_result := v_result || jsonb_build_object(
                'categoryId', v_comp_id,
                'count', v_total_count,
                'purchasePrice', v_comp_price
            );
        END IF;
    END LOOP;

    RETURN v_result;
END;
$BODY$;




-- FUNCTION: public.customer_balance(text)

-- DROP FUNCTION IF EXISTS public.customer_balance(text);

CREATE OR REPLACE FUNCTION public.customer_balance(
	user_id text)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE

BEGIN

END;
$BODY$;


-- FUNCTION: public.get_all_customers_with_balance(text, text, integer, integer)

-- DROP FUNCTION IF EXISTS public.get_all_customers_with_balance(text, text, integer, integer);

CREATE OR REPLACE FUNCTION public.get_all_customers_with_balance(
	p_pos_id text DEFAULT NULL::text,
	p_search_term text DEFAULT NULL::text,
	p_limit integer DEFAULT 100,
	p_offset integer DEFAULT 0)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_result JSONB;
    v_customer_record RECORD;
    v_customers JSONB := '[]'::jsonb;
    v_customer_data JSONB;
    v_total_invoices DECIMAL(15, 3);
    v_total_receipts DECIMAL(15, 3);
    v_total_payments DECIMAL(15, 3);
    v_total_returns DECIMAL(15, 3);
    v_balance DECIMAL(15, 3);
    v_invoice_record RECORD;
    v_item RECORD;
    v_invoice_total DECIMAL(15, 3);
    v_total_count INT := 0;
BEGIN
    -- 1️⃣ حساب العدد الإجمالي
    IF p_pos_id IS NULL THEN
        SELECT COUNT(*) INTO v_total_count
        FROM "Customers" c;
    ELSE
        SELECT COUNT(*) INTO v_total_count
        FROM "Customers" c
        WHERE c.data->>'posId' = p_pos_id;
    END IF;

    -- 2️⃣ تجميع العملاء مع حساباتهم
    FOR v_customer_record IN (
        SELECT
            c.id,
            c.data
        FROM "Customers" c
        WHERE (p_pos_id IS NULL OR c.data->>'posId' = p_pos_id)
          AND (p_search_term IS NULL OR
               c.data->>'name' ILIKE '%' || p_search_term || '%' OR
               c.data->>'phone' ILIKE '%' || p_search_term || '%' OR
               c.data->>'address' ILIKE '%' || p_search_term || '%')
        ORDER BY c.data->>'name'
        LIMIT p_limit
        OFFSET p_offset
    ) LOOP
        -- إعادة تعيين المتغيرات لكل عميل
        v_total_invoices := 0;
        v_total_receipts := 0;
        v_total_payments := 0;
        v_total_returns := 0;
        v_balance := 0;

        -- 2️⃣ أ حساب الفواتير
        FOR v_invoice_record IN (
            SELECT ci.data
            FROM "CashInvoices" ci
            WHERE ci.data->>'customerId' = v_customer_record.id
              AND ci.data->>'type' IN ('1', '4', '5', '6', '7', '8', '9')
              AND (p_pos_id IS NULL OR ci.data->>'posId' = p_pos_id)
        ) LOOP
            v_invoice_total := 0;

            FOR v_item IN (
                SELECT jsonb_array_elements(v_invoice_record.data->'cartItems') as item
            ) LOOP
                v_invoice_total := v_invoice_total +
                    COALESCE((v_item.item->>'quantity')::DECIMAL, 0) *
                    COALESCE((v_item.item->>'price')::DECIMAL, 0) -
                    COALESCE((v_item.item->>'discountAmount')::DECIMAL, 0);
            END LOOP;

            v_invoice_total := v_invoice_total +
                COALESCE((v_invoice_record.data->>'deliveryAmount')::DECIMAL, 0) -
                COALESCE((v_invoice_record.data->>'discountAmount')::DECIMAL, 0) -
                COALESCE((v_invoice_record.data->>'paymentAmount')::DECIMAL, 0);

            v_total_invoices := v_total_invoices + GREATEST(v_invoice_total, 0);
        END LOOP;

        -- 2️⃣ ب حساب سندات القبض (أخذت من العميل)
        SELECT COALESCE(SUM((p.data->>'amount')::DECIMAL), 0)
        INTO v_total_receipts
        FROM "Payments" p
        WHERE p.data->>'customerId' = v_customer_record.id
          AND p.data->>'paymentFrom' = '2'
          AND (p_pos_id IS NULL OR p.data->>'posId' = p_pos_id);

        -- 2️⃣ ج حساب سندات الصرف (أعطيت العميل)
        SELECT COALESCE(SUM((p.data->>'amount')::DECIMAL), 0)
        INTO v_total_payments
        FROM "Payments" p
        WHERE p.data->>'customerId' = v_customer_record.id
          AND p.data->>'paymentFrom' = '1'
          AND (p_pos_id IS NULL OR p.data->>'posId' = p_pos_id);

        -- 2️⃣ د حساب المرتجعات
        FOR v_invoice_record IN (
            SELECT ci.data
            FROM "CashInvoices" ci
            WHERE ci.data->>'customerId' = v_customer_record.id
              AND ci.data->>'type' = '11'
              AND (p_pos_id IS NULL OR ci.data->>'posId' = p_pos_id)
        ) LOOP
            v_invoice_total := 0;

            FOR v_item IN (
                SELECT jsonb_array_elements(v_invoice_record.data->'cartItems') as item
            ) LOOP
                v_invoice_total := v_invoice_total +
                    COALESCE((v_item.item->>'quantity')::DECIMAL, 0) *
                    COALESCE((v_item.item->>'price')::DECIMAL, 0);
            END LOOP;

            v_total_returns := v_total_returns + v_invoice_total;
        END LOOP;

        -- 2️⃣ ه حساب الرصيد النهائي
        v_balance := v_total_invoices - v_total_receipts + v_total_payments - v_total_returns;

        -- تحديث الرصيد في جدول العميل
        UPDATE "Customers"
        SET data = jsonb_set(
            data,
            '{currentBalance}',
            to_jsonb(v_balance)
        )
        WHERE id = v_customer_record.id;

        -- 2️⃣ و بناء بيانات العميل
        v_customer_data := jsonb_build_object(
            'customerId', v_customer_record.id,
            'name', COALESCE(v_customer_record.data->>'name', ''),
            'phone', COALESCE(v_customer_record.data->>'phone', ''),
            'address', COALESCE(v_customer_record.data->>'address', ''),
            'posId', COALESCE(v_customer_record.data->>'posId', ''),
            'posManagerId', COALESCE(v_customer_record.data->>'posManagerId', ''),
            'isSync', COALESCE((v_customer_record.data->>'isSync')::BOOLEAN, false),
            'currentBalance', v_balance,
            'accountingInfo', jsonb_build_object(
                'totalInvoices', v_total_invoices,
                'totalReceipts', v_total_receipts,
                'totalPayments', v_total_payments,
                'totalReturns', v_total_returns,
                'balance', v_balance,
                'balanceStatus', CASE
                    WHEN v_balance > 0 THEN 'مدين'
                    WHEN v_balance < 0 THEN 'دائن'
                    ELSE 'متوازن'
                END
            )
        );

        -- إضافة العميل إلى القائمة
        v_customers := v_customers || v_customer_data;
    END LOOP;

    -- 3️⃣ إرجاع النتيجة النهائية مع معلومات إضافية
    v_result := jsonb_build_object(
        'success', true,
        'totalCount', v_total_count,
        'returnedCount', jsonb_array_length(v_customers),
        'pageLimit', p_limit,
        'pageOffset', p_offset,
        'posId', COALESCE(p_pos_id, 'ALL'),
        'customers', v_customers,
        'calculatedAt', TO_CHAR(NOW(), 'YYYY-MM-DD HH24:MI:SS')
    );

    RETURN v_result;

EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء جلب بيانات العملاء'
        );
END;
$BODY$;


-- FUNCTION: public.get_category_quantity(jsonb)

-- DROP FUNCTION IF EXISTS public.get_category_quantity(jsonb);

CREATE OR REPLACE FUNCTION public.get_category_quantity(
	p_entry_vouchers jsonb)
    RETURNS numeric
    LANGUAGE 'plpgsql'
    COST 100
    IMMUTABLE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_total NUMERIC := 0;
    v_voucher JSONB;
    v_entries JSONB;
BEGIN
    v_entries := CASE
        WHEN jsonb_typeof(p_entry_vouchers) = 'array' THEN p_entry_vouchers
        WHEN jsonb_typeof(p_entry_vouchers) = 'object' THEN jsonb_build_array(p_entry_vouchers)
        ELSE '[]'::JSONB
    END;

    FOR v_voucher IN SELECT value FROM jsonb_array_elements(v_entries)
    LOOP
        v_total := v_total + COALESCE((v_voucher->>'count')::NUMERIC, 0);
    END LOOP;

    RETURN v_total;
END;
$BODY$;


-- FUNCTION: public.get_customer_balance(text, text)

-- DROP FUNCTION IF EXISTS public.get_customer_balance(text, text);

CREATE OR REPLACE FUNCTION public.get_customer_balance(
	p_customer_id text,
	p_pos_id text DEFAULT NULL::text)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_balance DECIMAL(15, 3) := 0;
    v_total_invoices DECIMAL(15, 3) := 0;
    v_total_receipts DECIMAL(15, 3) := 0;    -- 🟢 سندات قبض: أخذت من العميل (تقل الرصيد)
    v_total_payments DECIMAL(15, 3) := 0;    -- 🔴 سندات صرف: أعطيت العميل (تزيد الرصيد)
    v_total_returns DECIMAL(15, 3) := 0;
    v_customer_name TEXT := '';
    v_customer_phone TEXT := '';
    v_customer_credit DECIMAL(15, 3) := 0;
    v_result JSONB;
    v_invoice_record RECORD;
    v_item RECORD;
    v_invoice_total DECIMAL(15, 3);
BEGIN
    -- 1️⃣ جلب بيانات العميل
    SELECT
        COALESCE(c.data->>'customerName', c.data->>'name', ''),
        COALESCE(c.data->>'customerPhone', c.data->>'phone', ''),
        COALESCE((c.data->>'creditLimit')::DECIMAL, 0)
    INTO v_customer_name, v_customer_phone, v_customer_credit
    FROM "Customers" c
    WHERE c.id = p_customer_id;

    -- 2️⃣ حساب إجمالي الفواتير (تزيد الرصيد)
    FOR v_invoice_record IN (
        SELECT ci.data
        FROM "CashInvoices" ci
        WHERE ci.data->>'customerId' = p_customer_id
          AND ci.data->>'type' IN ('1', '4', '5', '6', '7', '8', '9')
          AND (p_pos_id IS NULL OR ci.data->>'posId' = p_pos_id)
    ) LOOP
        v_invoice_total := 0;

        FOR v_item IN (
            SELECT jsonb_array_elements(v_invoice_record.data->'cartItems') as item
        ) LOOP
            v_invoice_total := v_invoice_total +
                COALESCE((v_item.item->>'quantity')::DECIMAL, 0) *
                COALESCE((v_item.item->>'price')::DECIMAL, 0) -
                COALESCE((v_item.item->>'discountAmount')::DECIMAL, 0);
        END LOOP;

        v_invoice_total := v_invoice_total +
            COALESCE((v_invoice_record.data->>'deliveryAmount')::DECIMAL, 0) -
            COALESCE((v_invoice_record.data->>'discountAmount')::DECIMAL, 0) -
            COALESCE((v_invoice_record.data->>'paymentAmount')::DECIMAL, 0);

        v_total_invoices := v_total_invoices + GREATEST(v_invoice_total, 0);
    END LOOP;

    -- 3️⃣ سندات قبض (Receipt Voucher): العميل أعطاني فلوس 🔻 تقلل الرصيد
    SELECT COALESCE(SUM((p.data->>'amount')::DECIMAL), 0)
    INTO v_total_receipts
    FROM "Payments" p
    WHERE p.data->>'customerId' = p_customer_id
      AND p.data->>'paymentFrom' = '2'
      AND (p_pos_id IS NULL OR p.data->>'posId' = p_pos_id);

    -- 4️⃣ سندات صرف (Payment Voucher): أنا أعطيت العميل فلوس 🔺 تزيد الرصيد
    SELECT COALESCE(SUM((p.data->>'amount')::DECIMAL), 0)
    INTO v_total_payments
    FROM "Payments" p
    WHERE p.data->>'customerId' = p_customer_id
      AND p.data->>'paymentFrom' = '1'
      AND (p_pos_id IS NULL OR p.data->>'posId' = p_pos_id);

    -- 5️⃣ المرتجعات (تقلل الرصيد)
    FOR v_invoice_record IN (
        SELECT ci.data
        FROM "CashInvoices" ci
        WHERE ci.data->>'customerId' = p_customer_id
          AND ci.data->>'type' = '11'
          AND (p_pos_id IS NULL OR ci.data->>'posId' = p_pos_id)
    ) LOOP
        v_invoice_total := 0;

        FOR v_item IN (
            SELECT jsonb_array_elements(v_invoice_record.data->'cartItems') as item
        ) LOOP
            v_invoice_total := v_invoice_total +
                COALESCE((v_item.item->>'quantity')::DECIMAL, 0) *
                COALESCE((v_item.item->>'price')::DECIMAL, 0);
        END LOOP;

        v_total_returns := v_total_returns + v_invoice_total;
    END LOOP;

    -- 6️⃣ المعادلة الصحيحة:
    --    الرصيد = الفواتير - سندات القبض + سندات الصرف - المرتجعات
    v_balance := v_total_invoices - v_total_receipts + v_total_payments - v_total_returns;

    -- 7️⃣ تحديث الرصيد الحالي
    UPDATE "Customers"
    SET data = jsonb_set(data, '{currentBalance}', to_jsonb(v_balance))
    WHERE id = p_customer_id;

    -- 8️⃣ النتيجة
    v_result := jsonb_build_object(
        'customerId', p_customer_id,
        'customerName', v_customer_name,
        'customerPhone', v_customer_phone,
        'totalInvoices', v_total_invoices,
        'totalReceipts', v_total_receipts,      -- أخذت منه 🟢
        'totalPayments', v_total_payments,      -- أعطيته 🔴
        'totalReturns', v_total_returns,
        'balance', v_balance,
        'creditLimit', v_customer_credit,
        'availableCredit', v_customer_credit - GREATEST(v_balance, 0),
        'balanceStatus', CASE
            WHEN v_balance > 0 THEN 'مدين'
            WHEN v_balance < 0 THEN 'دائن'
            ELSE 'متوازن'
        END,
        'calculatedAt', TO_CHAR(NOW(), 'YYYY-MM-DD HH24:MI:SS')
    );

    RETURN v_result;

EXCEPTION
    WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'error', SQLERRM, 'customerId', p_customer_id);
END;
$BODY$;


-- FUNCTION: public.get_first_expire_date(jsonb)

-- DROP FUNCTION IF EXISTS public.get_first_expire_date(jsonb);

CREATE OR REPLACE FUNCTION public.get_first_expire_date(
	p_entry_vouchers jsonb)
    RETURNS bigint
    LANGUAGE 'plpgsql'
    COST 100
    IMMUTABLE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_min_expire BIGINT := 0;
    v_voucher JSONB;
    v_entries JSONB;
    v_expire BIGINT;
BEGIN
    v_entries := CASE
        WHEN jsonb_typeof(p_entry_vouchers) = 'array' THEN p_entry_vouchers
        WHEN jsonb_typeof(p_entry_vouchers) = 'object' THEN jsonb_build_array(p_entry_vouchers)
        ELSE '[]'::JSONB
    END;

    FOR v_voucher IN SELECT value FROM jsonb_array_elements(v_entries)
    LOOP
        v_expire := (v_voucher->>'expireDate')::BIGINT;
        IF v_expire > 0 THEN
            IF v_min_expire = 0 OR v_expire < v_min_expire THEN
                v_min_expire := v_expire;
            END IF;
        END IF;
    END LOOP;

    RETURN v_min_expire;
END;
$BODY$;


-- FUNCTION: public.get_first_expire_date(jsonb)

-- DROP FUNCTION IF EXISTS public.get_first_expire_date(jsonb);

CREATE OR REPLACE FUNCTION public.get_first_expire_date(
	p_entry_vouchers jsonb)
    RETURNS bigint
    LANGUAGE 'plpgsql'
    COST 100
    IMMUTABLE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_min_expire BIGINT := 0;
    v_voucher JSONB;
    v_entries JSONB;
    v_expire BIGINT;
BEGIN
    v_entries := CASE
        WHEN jsonb_typeof(p_entry_vouchers) = 'array' THEN p_entry_vouchers
        WHEN jsonb_typeof(p_entry_vouchers) = 'object' THEN jsonb_build_array(p_entry_vouchers)
        ELSE '[]'::JSONB
    END;

    FOR v_voucher IN SELECT value FROM jsonb_array_elements(v_entries)
    LOOP
        v_expire := (v_voucher->>'expireDate')::BIGINT;
        IF v_expire > 0 THEN
            IF v_min_expire = 0 OR v_expire < v_min_expire THEN
                v_min_expire := v_expire;
            END IF;
        END IF;
    END LOOP;

    RETURN v_min_expire;
END;
$BODY$;


-- FUNCTION: public.get_first_expire_date(jsonb)

-- DROP FUNCTION IF EXISTS public.get_first_expire_date(jsonb);

CREATE OR REPLACE FUNCTION public.get_first_expire_date(
	p_entry_vouchers jsonb)
    RETURNS bigint
    LANGUAGE 'plpgsql'
    COST 100
    IMMUTABLE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_min_expire BIGINT := 0;
    v_voucher JSONB;
    v_entries JSONB;
    v_expire BIGINT;
BEGIN
    v_entries := CASE
        WHEN jsonb_typeof(p_entry_vouchers) = 'array' THEN p_entry_vouchers
        WHEN jsonb_typeof(p_entry_vouchers) = 'object' THEN jsonb_build_array(p_entry_vouchers)
        ELSE '[]'::JSONB
    END;

    FOR v_voucher IN SELECT value FROM jsonb_array_elements(v_entries)
    LOOP
        v_expire := (v_voucher->>'expireDate')::BIGINT;
        IF v_expire > 0 THEN
            IF v_min_expire = 0 OR v_expire < v_min_expire THEN
                v_min_expire := v_expire;
            END IF;
        END IF;
    END LOOP;

    RETURN v_min_expire;
END;
$BODY$;


-- FUNCTION: public.get_material_movement_report(text, text, text, text)

-- DROP FUNCTION IF EXISTS public.get_material_movement_report(text, text, text, text);

CREATE OR REPLACE FUNCTION public.get_material_movement_report(
	p_session_id text,
	p_category_id text DEFAULT NULL::text,
	p_main_item_id text DEFAULT NULL::text,
	p_sub_item_id text DEFAULT NULL::text)
    RETURNS TABLE(category_id text, category_name text, opening_balance numeric, add_from_voucher numeric, add_from_return_invoice numeric, add_from_cancel numeric, out_from_sale numeric, out_from_voucher numeric, out_from_supplier_return numeric, out_from_detective numeric, closing_balance numeric)
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
    ROWS 1000

AS $BODY$
BEGIN
    RETURN QUERY
    WITH movement_summary AS (
        SELECT
            ct.data->>'categoryId' as cat_id,
            -- الكميات الداخلة (transType = '1')
            SUM(CASE
                WHEN (ct.data->>'transType') = '1' AND (ct.data->>'transFrom') = '1'
                THEN (ct.data->>'quantityAfter')::numeric - (ct.data->>'quantityBefore')::numeric
                ELSE 0
            END) as add_from_voucher,

            SUM(CASE
                WHEN (ct.data->>'transType') = '1' AND (ct.data->>'transFrom') = '2'
                THEN (ct.data->>'quantityAfter')::numeric - (ct.data->>'quantityBefore')::numeric
                ELSE 0
            END) as add_from_return_invoice,

            SUM(CASE
                WHEN (ct.data->>'transType') = '1' AND (ct.data->>'transFrom') = '3'
                THEN (ct.data->>'quantityAfter')::numeric - (ct.data->>'quantityBefore')::numeric
                ELSE 0
            END) as add_from_cancel,

            -- الكميات الخارجة (transType = '2')
            SUM(CASE
                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '4'
                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                ELSE 0
            END) as out_from_sale,

            SUM(CASE
                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '5'
                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                ELSE 0
            END) as out_from_voucher,

            SUM(CASE
                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '6'
                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                ELSE 0
            END) as out_from_supplier_return,

            SUM(CASE
                WHEN (ct.data->>'transType') = '2' AND (ct.data->>'transFrom') = '7'
                THEN (ct.data->>'quantityBefore')::numeric - (ct.data->>'quantityAfter')::numeric
                ELSE 0
            END) as out_from_detective

        FROM "CategoryTransAction" ct
        WHERE (ct.data->>'sessionId') = p_session_id
            AND (p_category_id IS NULL OR (ct.data->>'categoryId') = p_category_id)
            AND (p_main_item_id IS NULL OR (ct.data->>'mainItemId') = p_main_item_id)
            AND (p_sub_item_id IS NULL OR (ct.data->>'subItemId') = p_sub_item_id)
        GROUP BY (ct.data->>'categoryId')
    ),
    opening_balance AS (
        SELECT DISTINCT ON (ct.data->>'categoryId')
            ct.data->>'categoryId' as cat_id,
            (ct.data->>'quantityBefore')::numeric as balance_before
        FROM "CategoryTransAction" ct
        WHERE (ct.data->>'sessionId') = p_session_id
            AND (p_category_id IS NULL OR (ct.data->>'categoryId') = p_category_id)
            AND (p_main_item_id IS NULL OR (ct.data->>'mainItemId') = p_main_item_id)
            AND (p_sub_item_id IS NULL OR (ct.data->>'subItemId') = p_sub_item_id)
        ORDER BY (ct.data->>'categoryId'), (ct.data->>'date')::bigint ASC
    )
    SELECT
        COALESCE(ms.cat_id, ob.cat_id) as category_id,
        COALESCE(c.data->>'ar_name', '') as category_name,
        COALESCE(ob.balance_before, 0) as opening_balance,
        COALESCE(ms.add_from_voucher, 0) as add_from_voucher,
        COALESCE(ms.add_from_return_invoice, 0) as add_from_return_invoice,
        COALESCE(ms.add_from_cancel, 0) as add_from_cancel,
        COALESCE(ms.out_from_sale, 0) as out_from_sale,
        COALESCE(ms.out_from_voucher, 0) as out_from_voucher,
        COALESCE(ms.out_from_supplier_return, 0) as out_from_supplier_return,
        COALESCE(ms.out_from_detective, 0) as out_from_detective,
        COALESCE(ob.balance_before, 0) +
        COALESCE(ms.add_from_voucher, 0) +
        COALESCE(ms.add_from_return_invoice, 0) +
        COALESCE(ms.add_from_cancel, 0) -
        (COALESCE(ms.out_from_sale, 0) +
         COALESCE(ms.out_from_voucher, 0) +
         COALESCE(ms.out_from_supplier_return, 0) +
         COALESCE(ms.out_from_detective, 0)) as closing_balance
    FROM movement_summary ms
    FULL OUTER JOIN opening_balance ob ON ms.cat_id = ob.cat_id
    LEFT JOIN "Categories" c ON c.id = COALESCE(ms.cat_id, ob.cat_id);
END;
$BODY$;


-- FUNCTION: public.get_sales_report(text, text, text, bigint, bigint)

-- DROP FUNCTION IF EXISTS public.get_sales_report(text, text, text, bigint, bigint);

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

    SUM(
        CASE
            WHEN (item->>'isPackage')::boolean THEN
                (item->>'quantity')::numeric *
                COALESCE((cat.data->>'packageItemsQuantity')::numeric, 1)
            ELSE
                (item->>'quantity')::numeric
        END
    ) AS sold_qty,

    AVG((item->>'price')::numeric) AS sell_price,

    SUM((item->>'totalPrice')::numeric) AS total_sales,

    SUM((item->>'discountAmount')::numeric) AS total_discount,

    SUM((c.data ->>'discountAmount')::numeric) AS discount,

    (cat.data ->>'purchasePrice')::numeric AS purchase_price,

    cat.data ->>'quantityType' AS quantity_type,

    cat.data ->>'serialNo' AS serial_no,

    COALESCE((cat.data ->>'packageItemsQuantity')::numeric,1) AS package_items_quantity

FROM public."CashInvoices" c
CROSS JOIN LATERAL jsonb_array_elements(c.data->'cartItems') item
JOIN public."Categories" cat
    ON cat.id = item->>'categoryId'

WHERE
    (p_pos_manager_id IS NULL OR p_pos_manager_id = '' OR c.data->>'posManagerId' = p_pos_manager_id)
AND (p_pos_id IS NULL OR p_pos_id = '' OR c.data->>'posId' = p_pos_id)
AND (p_user_id IS NULL OR p_user_id = '' OR c.data->>'lastUpdateByUserId' = p_user_id)
AND (p_date_from IS NULL OR (c.data->>'date')::bigint >= p_date_from)
AND (p_date_to IS NULL OR (c.data->>'date')::bigint <= p_date_to)
AND c.data->>'type' <> '11'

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


-- FUNCTION: public.merge_table(text, text, text, jsonb)

-- DROP FUNCTION IF EXISTS public.merge_table(text, text, text, jsonb);

CREATE OR REPLACE FUNCTION public.merge_table(
	p_source_table_id text,
	p_target_table_id text,
	p_hall_id text,
	p_user_info jsonb)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_source_table JSONB;
    v_target_table JSONB;
    v_hall_data JSONB;
    v_new_target JSONB;
    v_new_source JSONB;
    v_counter INT := 0;
    v_log_id TEXT;
    v_alerts JSONB := '[]'::JSONB;
    v_source_items JSONB;
    v_target_items JSONB;
    v_source_deleted JSONB;
    v_target_deleted JSONB;
    v_source_all_deleted JSONB;
    v_target_all_deleted JSONB;
    v_source_book_count INT;
    v_target_book_count INT;
BEGIN

    IF p_source_table_id = p_target_table_id THEN
        RETURN jsonb_build_object('success', false, 'message', 'اختر طاولتين مختلفتين');
    END IF;

    PERFORM id FROM "HallsTables"
    WHERE id IN (p_source_table_id, p_target_table_id)
    ORDER BY id FOR UPDATE;


    -- =====================================================
    -- 2. جلب بيانات الطاولة المصدر
    -- =====================================================
    SELECT data INTO v_source_table
    FROM "HallsTables"
    WHERE id = p_source_table_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Source table not found',
            'message', 'الطاولة المصدر غير موجودة'
        );
    END IF;


    -- التحقق من أن الطاولة المصدر محجوزة
    IF (v_source_table->>'available')::boolean = true THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Source table is not booked',
            'message', 'الطاولة المصدر غير محجوزة'
        );
    END IF;

    -- =====================================================
    -- 1. استخراج بيانات المستخدم (لا تتغير)
    -- =====================================================
    v_pos_id := v_source_table->>'posId';
    v_pos_manager_id := v_source_table->>'posManagerId';
    v_user_id := p_user_info->>'id';
    v_user_name := p_user_info->>'name';

    -- =====================================================
    -- 3. جلب بيانات الطاولة الهدف
    -- =====================================================
    SELECT data INTO v_target_table
    FROM "HallsTables"
    WHERE id = p_target_table_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Target table not found',
            'message', 'الطاولة الهدف غير موجودة'
        );
    END IF;

    IF v_target_table->>'posId' IS DISTINCT FROM v_pos_id
       OR v_target_table->>'posManagerId' IS DISTINCT FROM v_pos_manager_id THEN
        RETURN jsonb_build_object('success', false, 'message', 'الطاولتان تتبعان فرعين مختلفين');
    END IF;

    -- التحقق من أن الطاولة الهدف محجوزة
    IF (v_target_table->>'available')::boolean = true THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Target table is not booked',
            'message', 'الطاولة الهدف غير محجوزة'
        );
    END IF;

    -- =====================================================
    -- 4. جلب القاعة
    -- =====================================================
    SELECT data INTO v_hall_data
    FROM "Halls"
    WHERE id = p_hall_id;

    IF COALESCE((v_source_table->>'discount')::numeric, 0) <> 0
       AND (COALESCE((v_source_table->>'discountPercent')::boolean, false)
            OR (COALESCE((v_target_table->>'discount')::numeric, 0) <> 0
                AND COALESCE((v_target_table->>'discountPercent')::boolean, false))) THEN
        RETURN jsonb_build_object('success', false,
            'message', 'راجع الخصم النسبي على الطاولتين قبل الدمج');
    END IF;

    -- حفظ أرقام الحجز قبل التعديل
    v_source_book_count := COALESCE((v_source_table->>'bookCount')::INT, 0);
    v_target_book_count := COALESCE((v_target_table->>'bookCount')::INT, 0);

    -- =====================================================
    -- 5. بدء الترانزاكشن
    -- =====================================================
    BEGIN

        -- دمج المواد والمحذوفات
        v_source_items := COALESCE(v_source_table->'invItems', '[]'::JSONB);
        v_target_items := COALESCE(v_target_table->'invItems', '[]'::JSONB);
        v_source_deleted := COALESCE(v_source_table->'deletedInvItems', '[]'::JSONB);
        v_target_deleted := COALESCE(v_target_table->'deletedInvItems', '[]'::JSONB);
        v_source_all_deleted := COALESCE(v_source_table->'allDeletedInvItems', '[]'::JSONB);
        v_target_all_deleted := COALESCE(v_target_table->'allDeletedInvItems', '[]'::JSONB);

        -- =====================================================
        -- 6. بناء بيانات الطاولة الهدف الجديدة
        -- =====================================================
        v_new_target := jsonb_build_object(
            'id', p_target_table_id,
            'name', v_target_table->>'name',
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', p_hall_id,
            'hallName', COALESCE(v_hall_data->>'name', ''),
            'available', false,
            'printedBill', false,
            'isSync', false,
            'bookedByUserId', v_target_table->>'bookedByUserId',
            'bookedByUserName', v_target_table->>'bookedByUserName',
            'note', COALESCE(v_target_table->>'note', ''),
            'bookFrom', LEAST(
                COALESCE((v_source_table->>'bookFrom')::BIGINT, v_now),
                COALESCE((v_target_table->>'bookFrom')::BIGINT, v_now)
            ),
            'bookTo', 0,
            'billNo', 0,
            'bookCount', v_target_book_count,  -- نحافظ على رقم حجز الهدف
            'discount', COALESCE((v_target_table->>'discount')::NUMERIC, 0) +
                        COALESCE((v_source_table->>'discount')::NUMERIC, 0),
            'discountPercent', COALESCE((v_target_table->>'discount')::NUMERIC, 0) <> 0 AND
                               COALESCE((v_target_table->>'discountPercent')::BOOLEAN, false),
            'invItems', v_source_items || v_target_items,
            'deletedInvItems', v_source_deleted || v_target_deleted,
            'allDeletedInvItems', v_source_all_deleted || v_target_all_deleted
        );

        -- =====================================================
        -- 7. تفريغ الطاولة المصدر
        -- =====================================================
        v_new_source := jsonb_build_object(
            'id', p_source_table_id,
            'name', v_source_table->>'name',
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', v_source_table->>'hallId',
            'hallName', v_source_table->>'hallName',
            'available', true,
            'printedBill', false,
            'isSync', false,
            'bookedByUserId', '',
            'bookedByUserName', '',
            'note', '',
            'bookFrom', 0,
            'bookTo', 0,
            'billNo', 0,
            'bookCount', 0,
            'discount', 0,
            'discountPercent', false,
            'invItems', '[]'::JSONB,
            'deletedInvItems', '[]'::JSONB,
            'allDeletedInvItems', '[]'::JSONB
        );

        -- =====================================================
        -- 8. تحديث الطاولات في قاعدة البيانات
        -- =====================================================
        UPDATE "HallsTables"
        SET data = v_new_target,
            updated_at = NOW()
        WHERE id = p_target_table_id;

        UPDATE "HallsTables"
        SET data = v_new_source,
            updated_at = NOW()
        WHERE id = p_source_table_id;

        -- =====================================================
        -- 9. تسجيل Log للدمج (type 3) - للطاولة الهدف
        -- =====================================================
        v_counter := v_counter + 1;
        v_log_id := p_target_table_id || '_MG_' || v_now;

        INSERT INTO "TableLog" (id, data)
        VALUES (
            v_log_id,
            jsonb_build_object(
                'id', v_log_id,
                'posId', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'tableId', p_target_table_id,
                'tableName', v_target_table->>'name',
                'hallId', p_hall_id,
                'hallName', COALESCE(v_hall_data->>'name', ''),
                'billNo', 0,
                'orderNo', 0,
                'bookCount', v_target_book_count,
                'date', v_now,
                'type', '3',
                'transByUserId', v_user_id,
                'transByUserName', v_user_name,
                'hallBefore', v_target_table,
                'hallAfter', v_new_target
            )
        );

        -- =====================================================
        -- 10. تسجيل Log لإنهاء حجز المصدر (type 2)
        -- =====================================================
        v_counter := v_counter + 1;
        v_log_id := p_source_table_id || '_CE_' || v_now;

        INSERT INTO "TableLog" (id, data)
        VALUES (
            v_log_id,
            jsonb_build_object(
                'id', v_log_id,
                'posId', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'tableId', p_source_table_id,
                'tableName', v_source_table->>'name',
                'hallId', v_source_table->>'hallId',
                'hallName', v_source_table->>'hallName',
                'billNo', 0,
                'orderNo', 0,
                'bookCount', v_source_book_count,
                'date', v_now,
                'type', '2',
                'transByUserId', v_user_id,
                'transByUserName', v_user_name,
                'hallBefore', v_source_table,
                'hallAfter', v_new_source
            )
        );

        -- =====================================================
        -- 11. إضافة إلى task_queue للمزامنة
        -- =====================================================
        PERFORM public.queue_hall_table_change(v_now, p_source_table_id, v_new_source, v_pos_manager_id, v_pos_id);
        PERFORM public.queue_hall_table_change(v_now + 1, p_target_table_id, v_new_target, v_pos_manager_id, v_pos_id);

        -- =====================================================
        -- 12. إرجاع النتيجة
        -- =====================================================
        RETURN jsonb_build_object(
            'success', true,
            'source_table', p_source_table_id,
            'target_table', p_target_table_id,
            'source_book_count', v_source_book_count,
            'target_book_count', v_target_book_count,
            'alerts', v_alerts,
            'message', 'تم دمج الطاولات بنجاح'
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء دمج الطاولات'
        );
    END;
END;
$BODY$;


-- FUNCTION: public.move_table(text, text, text, jsonb)

-- DROP FUNCTION IF EXISTS public.move_table(text, text, text, jsonb);

CREATE OR REPLACE FUNCTION public.move_table(
	p_source_table_id text,
	p_target_table_id text,
	p_hall_id text,
	p_user_info jsonb)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_source_table JSONB;
    v_target_table JSONB;
    v_hall_data JSONB;
    v_new_target JSONB;
    v_new_source JSONB;
    v_counter INT := 0;
    v_log_id TEXT;
    v_alerts JSONB := '[]'::JSONB;
    v_source_items JSONB;
    v_target_items JSONB;
    v_source_deleted JSONB;
    v_target_deleted JSONB;
    v_source_all_deleted JSONB;
    v_target_all_deleted JSONB;
    v_source_book_count INT;
    v_target_book_count INT;
BEGIN

    IF p_source_table_id = p_target_table_id THEN
        RETURN jsonb_build_object('success', false, 'message', 'اختر طاولتين مختلفتين');
    END IF;

    PERFORM id FROM "HallsTables"
    WHERE id IN (p_source_table_id, p_target_table_id)
    ORDER BY id FOR UPDATE;


    -- =====================================================
    -- 2. جلب بيانات الطاولة المصدر
    -- =====================================================
    SELECT data INTO v_source_table
    FROM "HallsTables"
    WHERE id = p_source_table_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Source table not found',
            'message', 'الطاولة المصدر غير موجودة'
        );
    END IF;

	    -- =====================================================
    -- 1. استخراج بيانات المستخدم (لا تتغير)
    -- =====================================================
    v_pos_id := v_source_table->>'posId';
    v_pos_manager_id := v_source_table->>'posManagerId';
    v_user_id := p_user_info->>'id';
    v_user_name := p_user_info->>'name';

    -- التحقق من أن الطاولة المصدر محجوزة
    IF (v_source_table->>'available')::boolean = true THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Source table is not booked',
            'message', 'الطاولة المصدر غير محجوزة'
        );
    END IF;

    -- =====================================================
    -- 3. جلب بيانات الطاولة الهدف
    -- =====================================================
    SELECT data INTO v_target_table
    FROM "HallsTables"
    WHERE id = p_target_table_id;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Target table not found',
            'message', 'الطاولة الهدف غير موجودة'
        );
    END IF;

    IF v_target_table->>'posId' IS DISTINCT FROM v_pos_id
       OR v_target_table->>'posManagerId' IS DISTINCT FROM v_pos_manager_id THEN
        RETURN jsonb_build_object('success', false, 'message', 'الطاولتان تتبعان فرعين مختلفين');
    END IF;

    -- التحقق من أن الطاولة الهدف فارغة
    IF (v_target_table->>'available')::boolean = false THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Target table is already booked',
            'message', 'الطاولة الهدف محجوزة مسبقاً'
        );
    END IF;

    -- =====================================================
    -- 4. جلب القاعة
    -- =====================================================
    SELECT data INTO v_hall_data
    FROM "Halls"
    WHERE id = p_hall_id;

    -- حفظ أرقام الحجز قبل التعديل
    v_source_book_count := COALESCE((v_source_table->>'bookCount')::INT, 0);
    v_target_book_count := COALESCE((v_target_table->>'bookCount')::INT, 0);

    -- =====================================================
    -- 5. بدء الترانزاكشن
    -- =====================================================
    BEGIN

        -- دمج المواد والمحذوفات
        v_source_items := COALESCE(v_source_table->'invItems', '[]'::JSONB);
        v_target_items := COALESCE(v_target_table->'invItems', '[]'::JSONB);
        v_source_deleted := COALESCE(v_source_table->'deletedInvItems', '[]'::JSONB);
        v_target_deleted := COALESCE(v_target_table->'deletedInvItems', '[]'::JSONB);
        v_source_all_deleted := COALESCE(v_source_table->'allDeletedInvItems', '[]'::JSONB);
        v_target_all_deleted := COALESCE(v_target_table->'allDeletedInvItems', '[]'::JSONB);

        -- =====================================================
        -- 6. بناء بيانات الطاولة الهدف الجديدة
        -- =====================================================
        v_new_target := jsonb_build_object(
            'id', v_target_table->>'id',
            'name', v_target_table->>'name',
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', COALESCE(v_target_table->>'hallId', ''),
            'hallName', COALESCE(v_target_table->>'hallName', ''),
            'available', false,
            'printedBill', false,
            'isSync', false,
            'bookedByUserId', v_source_table->>'bookedByUserId',
            'bookedByUserName', v_source_table->>'bookedByUserName',
            'note', COALESCE(v_source_table->>'note', ''),
            'bookFrom', v_now,
            'bookTo', 0,
            'billNo', 0,
            'bookCount', v_source_book_count,
            'discount', COALESCE((v_source_table->>'discount')::NUMERIC, 0),
            'discountPercent', COALESCE((v_source_table->>'discountPercent')::BOOLEAN, false),
            'invItems', v_source_items || v_target_items,
            'deletedInvItems', v_source_deleted || v_target_deleted,
            'allDeletedInvItems', v_source_all_deleted || v_target_all_deleted
        );

        -- =====================================================
        -- 7. تفريغ الطاولة المصدر
        -- =====================================================
        v_new_source := jsonb_build_object(
            'id', p_source_table_id,
            'name', v_source_table->>'name',
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', v_source_table->>'hallId',
            'hallName', v_source_table->>'hallName',
            'available', true,
            'printedBill', false,
            'isSync', false,
            'bookedByUserId', '',
            'bookedByUserName', '',
            'note', '',
            'bookFrom', 0,
            'bookTo', 0,
            'billNo', 0,
            'bookCount', 0,
            'discount', 0,
            'discountPercent', false,
            'invItems', '[]'::JSONB,
            'deletedInvItems', '[]'::JSONB,
            'allDeletedInvItems', '[]'::JSONB
        );

        -- =====================================================
        -- 8. تحديث الطاولات في قاعدة البيانات
        -- =====================================================
        UPDATE "HallsTables"
        SET data = v_new_target,
            updated_at = NOW()
        WHERE id = p_target_table_id;

        UPDATE "HallsTables"
        SET data = v_new_source,
            updated_at = NOW()
        WHERE id = p_source_table_id;

        -- =====================================================
        -- 9. تسجيل Log للنقل (type 4) - للطاولة الهدف
        -- =====================================================
        v_counter := v_counter + 1;
        v_log_id := p_target_table_id || '_MT_' || v_now;

        INSERT INTO "TableLog" (id, data)
        VALUES (
            v_log_id,
            jsonb_build_object(
                'id', v_log_id,
                'posId', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'tableId', p_target_table_id,
                'tableName', v_target_table->>'name',
                'hallId', p_hall_id,
                'hallName', COALESCE(v_hall_data->>'name', ''),
                'billNo', 0,
                'orderNo', 0,
                'bookCount', v_source_book_count,
                'date', v_now,
                'type', '4',
                'transByUserId', v_user_id,
                'transByUserName', v_user_name,
                'hallBefore', v_target_table,
                'hallAfter', v_new_target
            )
        );

        -- =====================================================
        -- 10. تسجيل Log لإنهاء حجز المصدر (type 2)
        -- =====================================================
        v_counter := v_counter + 1;
        v_log_id := p_source_table_id || '_CE_' || v_now;

        INSERT INTO "TableLog" (id, data)
        VALUES (
            v_log_id,
            jsonb_build_object(
                'id', v_log_id,
                'posId', v_pos_id,
                'posManagerId', v_pos_manager_id,
                'tableId', p_source_table_id,
                'tableName', v_source_table->>'name',
                'hallId', v_source_table->>'hallId',
                'hallName', v_source_table->>'hallName',
                'billNo', 0,
                'orderNo', 0,
                'bookCount', v_source_book_count,
                'date', v_now,
                'type', '2',
                'transByUserId', v_user_id,
                'transByUserName', v_user_name,
                'hallBefore', v_source_table,
                'hallAfter', v_new_source
            )
        );

        -- =====================================================
        -- 11. إضافة إلى task_queue للمزامنة
        -- =====================================================
        PERFORM public.queue_hall_table_change(v_now, p_source_table_id, v_new_source, v_pos_manager_id, v_pos_id);
        PERFORM public.queue_hall_table_change(v_now + 1, p_target_table_id, v_new_target, v_pos_manager_id, v_pos_id);

        -- =====================================================
        -- 12. إرجاع النتيجة
        -- =====================================================
        RETURN jsonb_build_object(
            'success', true,
            'source_table', p_source_table_id,
            'target_table', p_target_table_id,
            'source_book_count', v_source_book_count,
            'target_book_count', v_target_book_count,
            'alerts', v_alerts,
            'message', 'تم نقل الطاولة بنجاح'
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء نقل الطاولة'
        );
    END;
END;
$BODY$;


-- FUNCTION: public.process_category_update(text, numeric, text, text, text, integer, bigint, text, text, text, text, text, jsonb)

-- DROP FUNCTION IF EXISTS public.process_category_update(text, numeric, text, text, text, integer, bigint, text, text, text, text, text, jsonb);

CREATE OR REPLACE FUNCTION public.process_category_update(
	p_category_id text,
	p_quantity_diff numeric,
	p_trans_type text,
	p_trans_from text,
	p_invoice_id text,
	p_counter integer,
	p_now bigint,
	p_user_id text,
	p_user_name text,
	p_session_id text,
	p_pos_id text,
	p_pos_manager_id text,
	INOUT p_alerts jsonb)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_category_record RECORD;
    v_quantity_before NUMERIC;
    v_quantity_after NUMERIC;
    v_entry_vouchers JSONB;
    v_new_entry_vouchers JSONB;
    v_purchase_price NUMERIC;
    v_has_alarm BOOLEAN;
    v_expire_date BIGINT;
    v_price NUMERIC;
BEGIN
    -- جلب المادة
    SELECT data INTO v_category_record
    FROM "Categories"
    WHERE id = p_category_id;

    IF NOT FOUND THEN
        RAISE NOTICE 'Category not found: %', p_category_id;
        RETURN;
    END IF;

    v_quantity_before := get_category_quantity(v_category_record.data);

    -- تحديد السعر (نأخذ من entryVouchers إن وجد)
    v_price := COALESCE(
        (v_category_record.data->'entryVouchers'->0->>'price')::NUMERIC,
        (v_category_record.data->>'purchasePrice')::NUMERIC,
        0
    );

    -- تحديث الـ entryVouchers
    v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
    v_new_entry_vouchers := update_entry_vouchers(
        v_entry_vouchers,
        p_quantity_diff,
        p_trans_type,
        v_price::TEXT
    );
    v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

    -- تحديث المادة
    UPDATE "Categories"
    SET data = jsonb_set(
        jsonb_set(
            v_category_record.data,
            '{entryVouchers}',
            v_new_entry_vouchers
        ),
        '{purchasePrice}',
        to_jsonb(v_purchase_price)
    ),
    updated_at = NOW()
    WHERE id = p_category_id;

    v_quantity_after := get_category_quantity(v_new_entry_vouchers);

    -- تسجيل حركة المخزون
    INSERT INTO "CategoryTransAction" (id, data)
    VALUES (
        p_invoice_id || '_U_' || p_counter,
        jsonb_build_object(
            'id', p_invoice_id || '_U_' || p_counter,
            'categoryId', p_category_id,
            'categoryName', COALESCE(v_category_record.data->>'ar_name', ''),
            'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
            'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
            'userId', p_user_id,
            'userName', p_user_name,
            'sessionId', p_session_id,
            'posId', p_pos_id,
            'posManagerId', p_pos_manager_id,
            'transType', p_trans_type,
            'transFrom', p_trans_from,
            'date', p_now + p_counter,
            'quantityBefore', v_quantity_before,
            'quantityAfter', v_quantity_after
        )
    );

    -- فحص التنبيهات
    v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
    IF v_has_alarm THEN
        IF v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
            p_alerts := p_alerts || jsonb_build_object(
                'name', 'كمية ' || COALESCE(v_category_record.data->>'ar_name', '') || ' منخفضة',
                'type', '1',
                'posId', p_pos_id,
                'posManagerId', p_pos_manager_id,
                'date', p_now + p_counter
            );
        END IF;

        v_expire_date := get_first_expire_date(v_new_entry_vouchers);
        IF v_expire_date > 0 AND v_expire_date < (p_now + 1209600000) THEN
            p_alerts := p_alerts || jsonb_build_object(
                'name', 'المادة ' || COALESCE(v_category_record.data->>'ar_name', '') || ' اقتربت صلاحيتها',
                'type', '2',
                'posId', p_pos_id,
                'posManagerId', p_pos_manager_id,
                'date', p_now + p_counter
            );
        END IF;
    END IF;

END;
$BODY$;



-- FUNCTION: public.update_entry_vouchers(jsonb, numeric, text, text)

-- DROP FUNCTION IF EXISTS public.update_entry_vouchers(jsonb, numeric, text, text);

CREATE OR REPLACE FUNCTION public.update_entry_vouchers(
	p_entry_vouchers jsonb,
	p_quantity numeric,
	p_trans_type text,
	p_price text)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_vouchers JSONB;
    v_remaining NUMERIC := p_quantity;
    v_new_voucher JSONB;
    v_temp_voucher JSONB;
    v_index INT;
    v_voucher_count INT;
    v_entries JSONB;
    v_price NUMERIC;
BEGIN
    v_price := COALESCE(p_price::NUMERIC, 0);

    v_entries := CASE
        WHEN jsonb_typeof(p_entry_vouchers) = 'array' THEN p_entry_vouchers
        WHEN jsonb_typeof(p_entry_vouchers) = 'object' THEN jsonb_build_array(p_entry_vouchers)
        ELSE '[]'::JSONB
    END;

    v_vouchers := v_entries;

    IF p_quantity = 0 THEN
        RETURN v_vouchers;
    END IF;

    IF p_trans_type = '1' THEN
        -- إضافة كميات (مرتجع)
        FOR v_index IN 0..jsonb_array_length(v_vouchers)-1 LOOP
            v_temp_voucher := v_vouchers->v_index;
            IF (v_temp_voucher->>'count')::NUMERIC < 0 THEN
                v_remaining := v_remaining + (v_temp_voucher->>'count')::NUMERIC;
                v_vouchers := v_vouchers - v_index;
                EXIT;
            END IF;
        END LOOP;

        v_new_voucher := jsonb_build_object(
            'count', v_remaining,
            'price', v_price,
            'categoryId', COALESCE(v_temp_voucher->>'categoryId', ''),
            'expireDate', COALESCE((v_temp_voucher->>'expireDate')::BIGINT, 0),
            'productionDate', COALESCE((v_temp_voucher->>'productionDate')::BIGINT, 0),
            'isPackage', COALESCE((v_temp_voucher->>'isPackage')::BOOLEAN, false),
            'discount', COALESCE((v_temp_voucher->>'discount')::NUMERIC, 0)
        );

        v_vouchers := v_vouchers || v_new_voucher;

    ELSE
        -- خصم كميات (بيع)
        v_voucher_count := jsonb_array_length(v_vouchers);

        FOR v_index IN 0..v_voucher_count-1 LOOP
            IF v_remaining <= 0 THEN
                EXIT;
            END IF;

            v_temp_voucher := v_vouchers->v_index;
            IF (v_temp_voucher->>'count')::NUMERIC > 0 THEN
                IF (v_temp_voucher->>'count')::NUMERIC >= v_remaining THEN
                    v_temp_voucher := jsonb_set(v_temp_voucher, '{count}', to_jsonb((v_temp_voucher->>'count')::NUMERIC - v_remaining));
                    v_vouchers := jsonb_set(v_vouchers, ARRAY[v_index::TEXT], v_temp_voucher);
                    v_remaining := 0;
                ELSE
                    v_remaining := v_remaining - (v_temp_voucher->>'count')::NUMERIC;
                    v_temp_voucher := jsonb_set(v_temp_voucher, '{count}', to_jsonb(0));
                    v_vouchers := jsonb_set(v_vouchers, ARRAY[v_index::TEXT], v_temp_voucher);
                END IF;
            END IF;
        END LOOP;

        IF v_remaining > 0 THEN
            v_new_voucher := jsonb_build_object(
                'count', -v_remaining,
                'price', v_price,
                'categoryId', COALESCE(v_temp_voucher->>'categoryId', ''),
                'expireDate', COALESCE((v_temp_voucher->>'expireDate')::BIGINT, 0),
                'productionDate', COALESCE((v_temp_voucher->>'productionDate')::BIGINT, 0),
                'isPackage', COALESCE((v_temp_voucher->>'isPackage')::BOOLEAN, false),
                'discount', COALESCE((v_temp_voucher->>'discount')::NUMERIC, 0)
            );
            v_vouchers := v_vouchers || v_new_voucher;
        END IF;

        -- حذف الفاوجرات التي قيمتها 0 (ما عدا آخر واحد)
        v_voucher_count := jsonb_array_length(v_vouchers);
        FOR v_index IN REVERSE v_voucher_count-1..0 LOOP
            v_temp_voucher := v_vouchers->v_index;
            IF (v_temp_voucher->>'count')::NUMERIC = 0 AND v_index < v_voucher_count-1 THEN
                v_vouchers := v_vouchers - v_index;
            END IF;
        END LOOP;
    END IF;

    RETURN v_vouchers;
END;
$BODY$;




-- =====================================================
-- FUNCTION: public.update_invoice(jsonb, jsonb, jsonb, boolean, boolean)
-- النسخة المدمجة مع flatten_production_equation
-- =====================================================

-- DROP FUNCTION IF EXISTS public.update_invoice(jsonb, jsonb, jsonb, boolean, boolean);

CREATE OR REPLACE FUNCTION public.update_invoice(
	p_invoice_data jsonb,
	p_items_data jsonb,
	p_user_info jsonb,
	p_update_bill_no boolean DEFAULT true,
	p_from_sync boolean DEFAULT false)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_invoice_id TEXT;
    v_invoice_type TEXT;
    v_payment_type TEXT;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_session_id TEXT;
    v_old_invoice_data JSONB;
    v_old_items JSONB;
    v_new_items JSONB;
    v_item_record RECORD;
    v_old_item RECORD;
    v_new_item RECORD;
    v_comp_record RECORD;
    v_current_comp JSONB;
    v_category_record RECORD;
    v_category_id TEXT;
    v_quantity_diff NUMERIC;
    v_actual_quantity_diff NUMERIC;
    v_package_items_quantity NUMERIC;
    v_quantity_before NUMERIC;
    v_quantity_after NUMERIC;
    v_trans_from TEXT := '8';
    v_trans_type TEXT;
    v_entry_vouchers JSONB;
    v_new_entry_vouchers JSONB;
    v_purchase_price NUMERIC;
    v_last_purchase_price NUMERIC;
    v_alerts JSONB := '[]'::JSONB;
    v_alert_item RECORD;
    v_has_alarm BOOLEAN;
    v_expire_date INT;
    v_pos_settings_data JSONB;
    v_current_invoice_count INT;
    v_counter INT := 0;
    v_seq_counter BIGINT := 0;
    v_found BOOLEAN;
    v_price NUMERIC;
    v_category_name TEXT;
    v_uid TEXT;
    v_uname TEXT;
    v_udate BIGINT;
    v_preserve_sale_origin BOOLEAN;
    v_has_installment_plan BOOLEAN := false;
    v_old_type TEXT;
    v_new_type TEXT;
BEGIN
    -- =====================================================
    -- 1. استخراج البيانات
    -- =====================================================
    v_invoice_id := p_invoice_data->>'id';
    v_new_type := p_invoice_data->>'type';
    v_payment_type := p_invoice_data->>'paymentType';
    v_pos_id := p_user_info->>'pointOfSaleId';
    v_pos_manager_id := p_user_info->>'posManagerId';
    v_user_id := p_user_info->>'id';
    v_user_name := p_user_info->>'name';
    v_session_id := p_user_info->>'sessionId';
    v_uid := p_invoice_data->>'uid';
    v_uname := p_invoice_data->>'uname';
    v_udate := p_invoice_data->>'udate';

    -- =====================================================
    -- 2. التحقق من وجود الفاتورة
    -- =====================================================
    SELECT data INTO v_old_invoice_data
    FROM "CashInvoices"
    WHERE id = v_invoice_id
    FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', FALSE,
            'error', 'Invoice not found',
            'message', 'الفاتورة غير موجودة'
        );
    END IF;

    -- المواد القديمة والجديدة ونوع الفاتورة القديم
    v_old_items := COALESCE(v_old_invoice_data->'cartItems', '[]'::JSONB);
    v_new_items := p_items_data;
    v_old_type := v_old_invoice_data->>'type';

    v_preserve_sale_origin := NOT p_from_sync AND NOT p_update_bill_no
        AND v_old_type IN ('1', '4', '8', '9')
        AND v_new_type IN ('1', '4', '8', '9')
        AND NULLIF(v_old_invoice_data->>'customerId', '') IS NOT NULL
        AND v_old_invoice_data->>'customerId' = p_invoice_data->>'customerId';

    IF v_preserve_sale_origin THEN
        IF v_old_invoice_data->>'posId' IS DISTINCT FROM v_pos_id
           OR v_old_invoice_data->>'posManagerId' IS DISTINCT FROM v_pos_manager_id THEN
            RETURN jsonb_build_object('success', false, 'message', 'الفاتورة غير تابعة للفرع الحالي.');
        END IF;
    END IF;

    IF v_preserve_sale_origin AND v_old_type <> v_new_type THEN
        IF NULLIF(v_session_id, '') IS NULL
           OR v_old_invoice_data->>'sessionId' IS DISTINCT FROM v_session_id
           OR to_regclass('public."Sessions"') IS NULL THEN
            RETURN jsonb_build_object('success', false, 'message', 'تعديل طريقة الدفع متاح فقط من جلسة الصندوق الأصلية المفتوحة.');
        END IF;

        PERFORM 1 FROM public."Sessions"
        WHERE id = v_session_id
          AND data->>'userId' = v_user_id
          AND data->>'posId' = v_pos_id
          AND data->>'posManagerId' = v_pos_manager_id
          AND data->>'dateEnd' = '0'
        FOR SHARE;
        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'message', 'جلسة الصندوق الأصلية مغلقة أو غير متاحة.');
        END IF;

        IF to_regclass('public."InstallmentPlans"') IS NOT NULL THEN
            SELECT EXISTS (
                SELECT 1 FROM public."InstallmentPlans"
                WHERE data->>'invoiceId' = v_invoice_id
                  AND data->>'posManagerId' = v_pos_manager_id
                  AND data->>'posId' = v_pos_id
            ) INTO v_has_installment_plan;
        END IF;
        IF v_has_installment_plan OR COALESCE((v_old_invoice_data->>'isInstallmented')::boolean, false) THEN
            RETURN jsonb_build_object('success', false, 'message', 'الفاتورة مرتبطة بخطة أقساط.');
        END IF;
    END IF;

    -- =====================================================
    -- 3. تحديث رقم الفاتورة حسب الشروط
    -- =====================================================
    IF p_update_bill_no THEN
        IF (v_payment_type = '3' AND v_new_type != '5') OR
           (v_payment_type = '6' AND v_new_type != '10') THEN

            SELECT data INTO v_pos_settings_data
            FROM "POS_settings"
            WHERE id = v_pos_id;

            IF NOT FOUND THEN
                v_pos_settings_data := jsonb_build_object(
                    'posId', v_pos_id,
                    'posManagerId', v_pos_manager_id,
                    'invoiceCount', 0,
                    'orderNo', 0
                );
                INSERT INTO "POS_settings" (id, data) VALUES (v_pos_id, v_pos_settings_data);
            END IF;

            v_current_invoice_count := COALESCE((v_pos_settings_data->>'invoiceCount')::INT, 0) + 1;
            v_pos_settings_data := jsonb_set(v_pos_settings_data, '{invoiceCount}', to_jsonb(v_current_invoice_count));
            UPDATE "POS_settings" SET data = v_pos_settings_data, updated_at = NOW() WHERE id = v_pos_id;
        END IF;
    END IF;

    -- =====================================================
    -- 4. تحديث الفاتورة في قاعدة البيانات
    -- =====================================================
    p_invoice_data := jsonb_build_object(
        'id', v_invoice_id,
        'posId', v_pos_id,
        'posManagerId', v_pos_manager_id,
        'userId', v_user_id,
        'userName', v_user_name,
        'sessionId', v_session_id,
        'date', COALESCE((v_old_invoice_data->>'date')::BIGINT, v_now),
        'lastUpdateDate', v_now,
        'lastUpdateByUserId', v_user_id,
        'lastUpdateByUserName', v_user_name,
        'billNo', COALESCE(v_current_invoice_count, (v_old_invoice_data->>'billNo')::INT, 0),
        'orderNo', COALESCE((p_invoice_data->>'orderNo')::INT, (v_old_invoice_data->>'orderNo')::INT, 0),
        'type', v_new_type,
        'paymentType', v_payment_type,
            'customerName', p_invoice_data->>'customerName',
			'customerAddress', p_invoice_data->>'customerAddress',
			'customerPhone', p_invoice_data->>'customerPhone',
            'customerId', p_invoice_data->>'customerId',
        'note', p_invoice_data->>'note',
		'takeawayNote', p_invoice_data->>'takeawayNote',
        'discountAmount', COALESCE((p_invoice_data->>'discountAmount')::NUMERIC, (v_old_invoice_data->>'discountAmount')::NUMERIC, 0),
        'isDisPercent', COALESCE((p_invoice_data->>'isDisPercent')::BOOLEAN, (v_old_invoice_data->>'isDisPercent')::BOOLEAN, false),
        'deliveryAmount', COALESCE((p_invoice_data->>'deliveryAmount')::NUMERIC, (v_old_invoice_data->>'deliveryAmount')::NUMERIC, 0),
        'paymentAmount', COALESCE((p_invoice_data->>'paymentAmount')::NUMERIC, (v_old_invoice_data->>'paymentAmount')::NUMERIC, 0),
        'tableServiceAmount', COALESCE((p_invoice_data->>'tableServiceAmount')::NUMERIC, (v_old_invoice_data->>'tableServiceAmount')::NUMERIC, 0),
        'deliveryMethodAmount', COALESCE((p_invoice_data->>'deliveryMethodAmount')::NUMERIC, (v_old_invoice_data->>'deliveryMethodAmount')::NUMERIC, 0),
        'deliveryMethodIsPercent', COALESCE((p_invoice_data->>'deliveryMethodIsPercent')::BOOLEAN, (v_old_invoice_data->>'deliveryMethodIsPercent')::BOOLEAN, false),
        'cartItems', v_new_items,
        'hallId', COALESCE(p_invoice_data->>'hallId', v_old_invoice_data->>'hallId', ''),
        'hallName', COALESCE(p_invoice_data->>'hallName', v_old_invoice_data->>'hallName', ''),
        'tableId', COALESCE(p_invoice_data->>'tableId', v_old_invoice_data->>'tableId', ''),
        'tableName', COALESCE(p_invoice_data->>'tableName', v_old_invoice_data->>'tableName', ''),
        'talabatCareemCode', COALESCE(p_invoice_data->>'talabatCareemCode', v_old_invoice_data->>'talabatCareemCode', ''),
        'deliveryMethodName', COALESCE(p_invoice_data->>'deliveryMethodName', v_old_invoice_data->>'deliveryMethodName', ''),
        'deliveryMethodId', COALESCE(p_invoice_data->>'deliveryMethodId', v_old_invoice_data->>'deliveryMethodId', ''),
        'tawasiDate', COALESCE((p_invoice_data->>'tawasiDate')::NUMERIC, 0),
		'isSync', COALESCE((p_invoice_data->>'isSync')::BOOLEAN, false),
		'uid', v_uid,
        'uname', v_uname,
        'udate', v_udate
    );

    IF v_preserve_sale_origin THEN
        p_invoice_data := v_old_invoice_data || p_invoice_data || jsonb_build_object(
            'userId', v_old_invoice_data->>'userId',
            'userName', v_old_invoice_data->>'userName',
            'sessionId', v_old_invoice_data->>'sessionId'
        );
    END IF;

    UPDATE "CashInvoices"
    SET data = p_invoice_data,
        updated_at = NOW()
    WHERE id = v_invoice_id;

    -- =====================================================
    -- 5. معالجة: فاتورة أصبحت ملغية (type = '3')
    -- =====================================================
    IF v_new_type = '3' AND v_old_type != '3' THEN

        -- نرجع كل الكميات للمخزون
        FOR v_old_item IN SELECT * FROM jsonb_array_elements(v_old_items)
        LOOP
            v_seq_counter := v_seq_counter + 1;
            v_category_id := v_old_item.value->>'categoryId';
            v_quantity_diff := (v_old_item.value->>'quantity')::NUMERIC;
            v_trans_type := '1';  -- إضافة للمخزون

            -- حساب الكمية الفعلية
            v_actual_quantity_diff := v_quantity_diff;
            IF (v_old_item.value->>'isPackage')::BOOLEAN = true THEN
                SELECT COALESCE((data->>'packageItemsQuantity')::NUMERIC, 1) INTO v_package_items_quantity
                FROM "Categories"
                WHERE id = v_category_id;
                v_actual_quantity_diff := v_quantity_diff * v_package_items_quantity;
            END IF;

            -- التحقق من وجود المادة
            SELECT data INTO v_category_record
            FROM "Categories"
            WHERE id = v_category_id;

            IF FOUND THEN
                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                v_quantity_before := COALESCE(
                    (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                     FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                    0
                );
                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                CASE v_category_record.data->>'categoryType'

                    WHEN '3' THEN
                        v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                        v_new_entry_vouchers := update_entry_vouchers(
                            v_entry_vouchers,
                            v_actual_quantity_diff,
                            v_trans_type,
                            (v_old_item.value->>'price')::TEXT
                        );
                        v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                        IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                            v_purchase_price := v_last_purchase_price;
                        END IF;

                        UPDATE "Categories"
                        SET data = jsonb_set(
                            jsonb_set(
                                v_category_record.data,
                                '{entryVouchers}',
                                v_new_entry_vouchers
                            ),
                            '{purchasePrice}',
                            to_jsonb(v_purchase_price)
                        ),
                        updated_at = NOW()
                        WHERE id = v_category_id;

                        v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                        INSERT INTO "CategoryTransAction" (id, data)
                        VALUES (
                            v_invoice_id || '_C_' || (v_now + v_seq_counter),
                            jsonb_build_object(
                                'id', v_invoice_id || '_C_' || (v_now + v_seq_counter),
                                'categoryId', v_category_id,
                                'categoryName', v_category_name,
                                'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                'userId', v_user_id,
                                'userName', v_user_name,
                                'sessionId', v_session_id,
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'transType', '1',
                                'transFrom', '3',
                                'date', v_now + v_seq_counter,
                                'quantityBefore', v_quantity_before,
                                'quantityAfter', v_quantity_after,
                                'uid', v_uid,
                                'uname', v_uname,
                                'udate', v_udate,
                                'note', 'إلغاء فاتورة'
                            )
                        );

                        -- فحص التنبيهات
                        v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                        IF v_has_alarm AND v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                            v_alerts := v_alerts || jsonb_build_object(
                                'name', 'كمية ' || v_category_name || ' منخفضة',
                                'type', '1',
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'date', v_now + v_seq_counter
                            );
                        END IF;

                    WHEN '4' THEN
                        SELECT data INTO v_category_record
                        FROM "Categories"
                        WHERE id = v_category_record.data->>'subItemId';

                        IF FOUND THEN
                            v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                            v_quantity_before := COALESCE(
                                (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                 FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                0
                            );
                            v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_actual_quantity_diff,
                                v_trans_type,
                                (v_old_item.value->>'price')::TEXT
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_record.data->>'id';

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_C_' || (v_now + v_seq_counter),
                                jsonb_build_object(
                                    'id', v_invoice_id || '_C_' || (v_now + v_seq_counter),
                                    'categoryId', v_category_record.data->>'id',
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', '1',
                                    'transFrom', '3',
                                    'date', v_now + v_seq_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after,
                                    'uid', v_uid,
                                    'uname', v_uname,
                                    'udate', v_udate,
                                    'note', 'إلغاء فاتورة'
                                )
                            );
                        END IF;

                    WHEN '5' THEN
                        -- 🔧 تفكيك معادلة الإنتاج (recursive) — إرجاع للكمية الأصلية
                        FOR v_comp_record IN
                            SELECT * FROM jsonb_array_elements(
                                flatten_production_equation(
                                    v_category_id,
                                    v_actual_quantity_diff,
                                    v_pos_id,
                                    v_pos_manager_id,
                                    v_invoice_id || '_C'
                                )
                            )
                        LOOP
                            v_seq_counter := v_seq_counter + 1;
                            v_current_comp := v_comp_record.value;
                            v_category_id := v_current_comp->>'categoryId';

                            SELECT data INTO v_category_record
                            FROM "Categories"
                            WHERE id = v_category_id;

                            IF NOT FOUND THEN
                                RAISE NOTICE '⚠️ Production component not found: %, skipping', v_category_id;
                                CONTINUE;
                            END IF;

                            v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                            -- 🔧 الكمية جاهزة من الدالة المساعدة
                            v_quantity_diff := (v_current_comp->>'count')::NUMERIC;
                            v_quantity_before := COALESCE(
                                (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                 FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                0
                            );
                            v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_quantity_diff,
                                v_trans_type,
                                v_current_comp->>'purchasePrice'
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_id;

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_C_' || (v_now + v_seq_counter),
                                jsonb_build_object(
                                    'id', v_invoice_id || '_C_' || (v_now + v_seq_counter),
                                    'categoryId', v_category_id,
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', '1',
                                    'transFrom', '3',
                                    'date', v_now + v_seq_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after,
                                    'uid', v_uid,
                                    'uname', v_uname,
                                    'udate', v_udate,
                                    'note', 'إلغاء فاتورة'
                                )
                            );
                        END LOOP;

                    ELSE
                        RAISE NOTICE 'Skipping category type: %', v_category_record.data->>'categoryType';
                END CASE;
            END IF;
        END LOOP;

    -- =====================================================
    -- 6. معالجة: فاتورة ملغية تم استرجاعها (من 3 إلى غير 3)
    -- =====================================================
    ELSIF v_new_type != '3' AND v_old_type = '3' THEN

        -- نخصم الكميات من المخزون (نفس منطق create_invoice)
        FOR v_new_item IN SELECT * FROM jsonb_array_elements(v_new_items)
        LOOP
            v_seq_counter := v_seq_counter + 1;
            v_category_id := v_new_item.value->>'categoryId';
            v_quantity_diff := (v_new_item.value->>'quantity')::NUMERIC;
            v_trans_type := '2';  -- خصم من المخزون

            -- حساب الكمية الفعلية
            v_actual_quantity_diff := v_quantity_diff;
            IF (v_new_item.value->>'isPackage')::BOOLEAN = true THEN
                SELECT COALESCE((data->>'packageItemsQuantity')::NUMERIC, 1) INTO v_package_items_quantity
                FROM "Categories"
                WHERE id = v_category_id;
                v_actual_quantity_diff := v_quantity_diff * v_package_items_quantity;
            END IF;

            -- التحقق من وجود المادة
            SELECT data INTO v_category_record
            FROM "Categories"
            WHERE id = v_category_id;

            IF FOUND THEN
                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                v_quantity_before := COALESCE(
                    (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                     FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                    0
                );
                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                CASE v_category_record.data->>'categoryType'

                    WHEN '3' THEN
                        v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                        v_new_entry_vouchers := update_entry_vouchers(
                            v_entry_vouchers,
                            v_actual_quantity_diff,
                            v_trans_type,
                            v_new_item.value->>'price'
                        );
                        v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                        IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                            v_purchase_price := v_last_purchase_price;
                            v_alerts := v_alerts || jsonb_build_object(
                                'name', '⚠️ تم بيع كمية أكبر من المتوفر من مادة: ' || v_category_name,
                                'type', '4',
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'date', v_now + v_seq_counter
                            );
                        END IF;

                        UPDATE "Categories"
                        SET data = jsonb_set(
                            jsonb_set(
                                v_category_record.data,
                                '{entryVouchers}',
                                v_new_entry_vouchers
                            ),
                            '{purchasePrice}',
                            to_jsonb(v_purchase_price)
                        ),
                        updated_at = NOW()
                        WHERE id = v_category_id;

                        v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                        INSERT INTO "CategoryTransAction" (id, data)
                        VALUES (
                            v_invoice_id || '_R_' || (v_now + v_seq_counter),
                            jsonb_build_object(
                                'id', v_invoice_id || '_R_' || (v_now + v_seq_counter),
                                'categoryId', v_category_id,
                                'categoryName', v_category_name,
                                'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                'userId', v_user_id,
                                'userName', v_user_name,
                                'sessionId', v_session_id,
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'transType', '2',
                                'transFrom', '9',
                                'date', v_now + v_seq_counter,
                                'quantityBefore', v_quantity_before,
                                'quantityAfter', v_quantity_after,
                                'uid', v_uid,
                                'uname', v_uname,
                                'udate', v_udate,
                                'note', 'استرجاع فاتورة ملغية'
                            )
                        );

                        -- فحص التنبيهات
                        v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                        IF v_has_alarm AND v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                            v_alerts := v_alerts || jsonb_build_object(
                                'name', 'كمية ' || v_category_name || ' منخفضة',
                                'type', '1',
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'date', v_now + v_seq_counter
                            );
                        END IF;

                        v_expire_date := get_first_expire_date(v_new_entry_vouchers);
                        IF v_has_alarm AND v_expire_date > 0 AND v_expire_date < (v_now + 1209600000) THEN
                            v_alerts := v_alerts || jsonb_build_object(
                                'name', 'المادة ' || v_category_name || ' اقتربت صلاحيتها',
                                'type', '2',
                                'posId', v_pos_id,
                                'posManagerId', v_pos_manager_id,
                                'date', v_now + v_seq_counter
                            );
                        END IF;

                    WHEN '4' THEN
                        SELECT data INTO v_category_record
                        FROM "Categories"
                        WHERE id = v_category_record.data->>'subItemId';

                        IF FOUND THEN
                            v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                            v_quantity_before := COALESCE(
                                (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                 FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                0
                            );
                            v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_actual_quantity_diff,
                                v_trans_type,
                                v_new_item.value->>'price'
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_record.data->>'id';

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_R_' || (v_now + v_seq_counter),
                                jsonb_build_object(
                                    'id', v_invoice_id || '_R_' || (v_now + v_seq_counter),
                                    'categoryId', v_category_record.data->>'id',
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', '2',
                                    'transFrom', '9',
                                    'date', v_now + v_seq_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after,
                                    'uid', v_uid,
                                    'uname', v_uname,
                                    'udate', v_udate,
                                    'note', 'استرجاع فاتورة ملغية'
                                )
                            );
                        END IF;

                    WHEN '5' THEN
                        -- 🔧 تفكيك معادلة الإنتاج (recursive) — خصم الكمية الجديدة
                        FOR v_comp_record IN
                            SELECT * FROM jsonb_array_elements(
                                flatten_production_equation(
                                    v_category_id,
                                    v_actual_quantity_diff,
                                    v_pos_id,
                                    v_pos_manager_id,
                                    v_invoice_id || '_R'
                                )
                            )
                        LOOP
                            v_seq_counter := v_seq_counter + 1;
                            v_current_comp := v_comp_record.value;
                            v_category_id := v_current_comp->>'categoryId';

                            SELECT data INTO v_category_record
                            FROM "Categories"
                            WHERE id = v_category_id;

                            IF NOT FOUND THEN
                                RAISE NOTICE '⚠️ Production component not found: %, skipping', v_category_id;
                                CONTINUE;
                            END IF;

                            v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                            -- 🔧 الكمية جاهزة من الدالة المساعدة
                            v_quantity_diff := (v_current_comp->>'count')::NUMERIC;
                            v_quantity_before := COALESCE(
                                (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                 FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                0
                            );
                            v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_quantity_diff,
                                v_trans_type,
                                v_current_comp->>'purchasePrice'
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_id;

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_R_' || (v_now + v_seq_counter),
                                jsonb_build_object(
                                    'id', v_invoice_id || '_R_' || (v_now + v_seq_counter),
                                    'categoryId', v_category_id,
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', '2',
                                    'transFrom', '9',
                                    'date', v_now + v_seq_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after,
                                    'uid', v_uid,
                                    'uname', v_uname,
                                    'udate', v_udate,
                                    'note', 'استرجاع فاتورة ملغية'
                                )
                            );
                        END LOOP;

                    ELSE
                        RAISE NOTICE 'Skipping category type: %', v_category_record.data->>'categoryType';
                END CASE;
            ELSE
                v_alerts := v_alerts || jsonb_build_object(
                    'name', 'المادة ' || v_category_id || ' غير موجودة',
                    'type', '3',
                    'posId', v_pos_id,
                    'posManagerId', v_pos_manager_id,
                    'date', v_now + v_seq_counter
                );
            END IF;
        END LOOP;

    -- =====================================================
    -- 7. المعالجة العادية (تعديلات عادية)
    -- =====================================================
    ELSE

        -- 7.1. معالجة المواد المحذوفة (إضافة للمخزون)
        FOR v_old_item IN SELECT * FROM jsonb_array_elements(v_old_items)
        LOOP
            v_found := FALSE;
            v_category_id := v_old_item.value->>'categoryId';

            FOR v_new_item IN SELECT * FROM jsonb_array_elements(v_new_items)
            LOOP
                IF v_new_item.value->>'categoryId' = v_category_id THEN
                    v_found := TRUE;
                    EXIT;
                END IF;
            END LOOP;

            IF NOT v_found THEN
                v_seq_counter := v_seq_counter + 1;
                v_quantity_diff := (v_old_item.value->>'quantity')::NUMERIC;
                v_trans_type := '1';  -- إضافة للمخزون

                -- حساب الكمية الفعلية
                v_actual_quantity_diff := v_quantity_diff;
                IF (v_old_item.value->>'isPackage')::BOOLEAN = true THEN
                    SELECT COALESCE((data->>'packageItemsQuantity')::NUMERIC, 1) INTO v_package_items_quantity
                    FROM "Categories"
                    WHERE id = v_category_id;
                    v_actual_quantity_diff := v_quantity_diff * v_package_items_quantity;
                END IF;

                -- التحقق من وجود المادة
                SELECT data INTO v_category_record
                FROM "Categories"
                WHERE id = v_category_id;

                IF FOUND THEN
                    v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                    v_quantity_before := COALESCE(
                        (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                         FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                        0
                    );
                    v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                    CASE v_category_record.data->>'categoryType'

                        WHEN '3' THEN
                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_actual_quantity_diff,
                                v_trans_type,
                                (v_old_item.value->>'price')::TEXT
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_id;

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_D_' || (v_now + v_seq_counter),
                                jsonb_build_object(
                                    'id', v_invoice_id || '_D_' || (v_now + v_seq_counter),
                                    'categoryId', v_category_id,
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', v_trans_type,
                                    'transFrom', v_trans_from,
                                    'date', v_now + v_seq_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after,
                                    'uid', v_uid,
                                    'uname', v_uname,
                                    'udate', v_udate,
                                    'note', 'حذف مادة'
                                )
                            );

                            -- فحص التنبيهات
                            v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                            IF v_has_alarm AND v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'كمية ' || v_category_name || ' منخفضة',
                                    'type', '1',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_seq_counter
                                );
                            END IF;

                        WHEN '4' THEN
                            SELECT data INTO v_category_record
                            FROM "Categories"
                            WHERE id = v_category_record.data->>'subItemId';

                            IF FOUND THEN
                                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                                v_quantity_before := COALESCE(
                                    (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                     FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                    0
                                );
                                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                                v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                                v_new_entry_vouchers := update_entry_vouchers(
                                    v_entry_vouchers,
                                    v_actual_quantity_diff,
                                    v_trans_type,
                                    (v_old_item.value->>'price')::TEXT
                                );
                                v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                                IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                    v_purchase_price := v_last_purchase_price;
                                END IF;

                                UPDATE "Categories"
                                SET data = jsonb_set(
                                    jsonb_set(
                                        v_category_record.data,
                                        '{entryVouchers}',
                                        v_new_entry_vouchers
                                    ),
                                    '{purchasePrice}',
                                    to_jsonb(v_purchase_price)
                                ),
                                updated_at = NOW()
                                WHERE id = v_category_record.data->>'id';

                                v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                                INSERT INTO "CategoryTransAction" (id, data)
                                VALUES (
                                    v_invoice_id || '_D_' || (v_now + v_seq_counter),
                                    jsonb_build_object(
                                        'id', v_invoice_id || '_D_' || (v_now + v_seq_counter),
                                        'categoryId', v_category_record.data->>'id',
                                        'categoryName', v_category_name,
                                        'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                        'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                        'userId', v_user_id,
                                        'userName', v_user_name,
                                        'sessionId', v_session_id,
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'transType', v_trans_type,
                                        'transFrom', v_trans_from,
                                        'date', v_now + v_seq_counter,
                                        'quantityBefore', v_quantity_before,
                                        'quantityAfter', v_quantity_after,
                                        'uid', v_uid,
                                        'uname', v_uname,
                                        'udate', v_udate,
                                        'note', 'حذف مادة'
                                    )
                                );
                            END IF;

                        WHEN '5' THEN
                            -- 🔧 تفكيك معادلة الإنتاج (recursive) — إضافة كمية المادة المحذوفة
                            FOR v_comp_record IN
                                SELECT * FROM jsonb_array_elements(
                                    flatten_production_equation(
                                        v_category_id,
                                        v_actual_quantity_diff,
                                        v_pos_id,
                                        v_pos_manager_id,
                                        v_invoice_id || '_D'
                                    )
                                )
                            LOOP
                                v_seq_counter := v_seq_counter + 1;
                                v_current_comp := v_comp_record.value;
                                v_category_id := v_current_comp->>'categoryId';

                                SELECT data INTO v_category_record
                                FROM "Categories"
                                WHERE id = v_category_id;

                                IF NOT FOUND THEN
                                    RAISE NOTICE '⚠️ Production component not found: %, skipping', v_category_id;
                                    CONTINUE;
                                END IF;

                                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                                -- 🔧 الكمية جاهزة من الدالة المساعدة
                                v_quantity_diff := (v_current_comp->>'count')::NUMERIC;
                                v_quantity_before := COALESCE(
                                    (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                     FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                    0
                                );
                                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                                v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                                v_new_entry_vouchers := update_entry_vouchers(
                                    v_entry_vouchers,
                                    v_quantity_diff,
                                    v_trans_type,
                                    v_current_comp->>'purchasePrice'
                                );
                                v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                                IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                    v_purchase_price := v_last_purchase_price;
                                END IF;

                                UPDATE "Categories"
                                SET data = jsonb_set(
                                    jsonb_set(
                                        v_category_record.data,
                                        '{entryVouchers}',
                                        v_new_entry_vouchers
                                    ),
                                    '{purchasePrice}',
                                    to_jsonb(v_purchase_price)
                                ),
                                updated_at = NOW()
                                WHERE id = v_category_id;

                                v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                                INSERT INTO "CategoryTransAction" (id, data)
                                VALUES (
                                    v_invoice_id || '_D_' || (v_now + v_seq_counter),
                                    jsonb_build_object(
                                        'id', v_invoice_id || '_D_' || (v_now + v_seq_counter),
                                        'categoryId', v_category_id,
                                        'categoryName', v_category_name,
                                        'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                        'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                        'userId', v_user_id,
                                        'userName', v_user_name,
                                        'sessionId', v_session_id,
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'transType', v_trans_type,
                                        'transFrom', v_trans_from,
                                        'date', v_now + v_seq_counter,
                                        'quantityBefore', v_quantity_before,
                                        'quantityAfter', v_quantity_after,
                                        'uid', v_uid,
                                        'uname', v_uname,
                                        'udate', v_udate,
                                        'note', 'حذف مادة'
                                    )
                                );
                            END LOOP;

                        ELSE
                            RAISE NOTICE 'Skipping category type: %', v_category_record.data->>'categoryType';
                    END CASE;
                ELSE
                    v_alerts := v_alerts || jsonb_build_object(
                        'name', 'المادة ' || v_category_id || ' غير موجودة',
                        'type', '3',
                        'posId', v_pos_id,
                        'posManagerId', v_pos_manager_id,
                        'date', v_now + v_seq_counter
                    );
                END IF;
            END IF;
        END LOOP;

        -- 7.2. معالجة المواد المضافة أو المتغيرة الكمية
        FOR v_new_item IN SELECT * FROM jsonb_array_elements(v_new_items)
        LOOP
            v_category_id := v_new_item.value->>'categoryId';
            v_quantity_diff := (v_new_item.value->>'quantity')::NUMERIC;

            -- البحث عن الكمية القديمة
            v_found := FALSE;
            FOR v_old_item IN SELECT * FROM jsonb_array_elements(v_old_items)
            LOOP
                IF v_old_item.value->>'categoryId' = v_category_id THEN
                    v_found := TRUE;
                    v_quantity_diff := (v_new_item.value->>'quantity')::NUMERIC - (v_old_item.value->>'quantity')::NUMERIC;
                    EXIT;
                END IF;
            END LOOP;

            IF v_quantity_diff != 0 THEN
                v_seq_counter := v_seq_counter + 1;

                -- حساب الكمية الفعلية
                v_actual_quantity_diff := ABS(v_quantity_diff);
                IF (v_new_item.value->>'isPackage')::BOOLEAN = true THEN
                    SELECT COALESCE((data->>'packageItemsQuantity')::NUMERIC, 1) INTO v_package_items_quantity
                    FROM "Categories"
                    WHERE id = v_category_id;
                    v_actual_quantity_diff := ABS(v_quantity_diff) * v_package_items_quantity;
                END IF;

                -- تحديد نوع الحركة
                IF v_quantity_diff > 0 THEN
                    v_trans_type := '2';  -- خصم من المخزون
                ELSE
                    v_trans_type := '1';  -- إضافة للمخزون
                END IF;

                -- التحقق من وجود المادة
                SELECT data INTO v_category_record
                FROM "Categories"
                WHERE id = v_category_id;

                IF FOUND THEN
                    v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                    v_quantity_before := COALESCE(
                        (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                         FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                        0
                    );
                    v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                    CASE v_category_record.data->>'categoryType'

                        WHEN '3' THEN
                            v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                            v_new_entry_vouchers := update_entry_vouchers(
                                v_entry_vouchers,
                                v_actual_quantity_diff,
                                v_trans_type,
                                v_new_item.value->>'price'
                            );
                            v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                            IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                v_purchase_price := v_last_purchase_price;
                                IF v_trans_type = '2' THEN
                                    v_alerts := v_alerts || jsonb_build_object(
                                        'name', '⚠️ تم بيع كمية أكبر من المتوفر من مادة: ' || v_category_name,
                                        'type', '4',
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'date', v_now + v_seq_counter
                                    );
                                END IF;
                            END IF;

                            UPDATE "Categories"
                            SET data = jsonb_set(
                                jsonb_set(
                                    v_category_record.data,
                                    '{entryVouchers}',
                                    v_new_entry_vouchers
                                ),
                                '{purchasePrice}',
                                to_jsonb(v_purchase_price)
                            ),
                            updated_at = NOW()
                            WHERE id = v_category_id;

                            v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                            INSERT INTO "CategoryTransAction" (id, data)
                            VALUES (
                                v_invoice_id || '_U_' || (v_now + v_seq_counter),
                                jsonb_build_object(
                                    'id', v_invoice_id || '_U_' || (v_now + v_seq_counter),
                                    'categoryId', v_category_id,
                                    'categoryName', v_category_name,
                                    'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                    'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                    'userId', v_user_id,
                                    'userName', v_user_name,
                                    'sessionId', v_session_id,
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'transType', v_trans_type,
                                    'transFrom', v_trans_from,
                                    'date', v_now + v_seq_counter,
                                    'quantityBefore', v_quantity_before,
                                    'quantityAfter', v_quantity_after,
                                    'uid', v_uid,
                                    'uname', v_uname,
                                    'udate', v_udate,
                                    'note', CASE
                                        WHEN v_quantity_diff > 0 THEN 'زيادة كمية'
                                        ELSE 'نقصان كمية'
                                    END
                                )
                            );

                            -- فحص التنبيهات
                            v_has_alarm := COALESCE((v_category_record.data->>'enableAlarm')::BOOLEAN, false);
                            IF v_has_alarm AND v_quantity_after < COALESCE((v_category_record.data->>'alarmAt')::NUMERIC, 0) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'كمية ' || v_category_name || ' منخفضة',
                                    'type', '1',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_seq_counter
                                );
                            END IF;

                            v_expire_date := get_first_expire_date(v_new_entry_vouchers);
                            IF v_has_alarm AND v_expire_date > 0 AND v_expire_date < (v_now + 1209600000) THEN
                                v_alerts := v_alerts || jsonb_build_object(
                                    'name', 'المادة ' || v_category_name || ' اقتربت صلاحيتها',
                                    'type', '2',
                                    'posId', v_pos_id,
                                    'posManagerId', v_pos_manager_id,
                                    'date', v_now + v_seq_counter
                                );
                            END IF;

                        WHEN '4' THEN
                            SELECT data INTO v_category_record
                            FROM "Categories"
                            WHERE id = v_category_record.data->>'subItemId';

                            IF FOUND THEN
                                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                                v_quantity_before := COALESCE(
                                    (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                     FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                    0
                                );
                                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                                v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                                v_new_entry_vouchers := update_entry_vouchers(
                                    v_entry_vouchers,
                                    v_actual_quantity_diff,
                                    v_trans_type,
                                    v_new_item.value->>'price'
                                );
                                v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                                IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                    v_purchase_price := v_last_purchase_price;
                                END IF;

                                UPDATE "Categories"
                                SET data = jsonb_set(
                                    jsonb_set(
                                        v_category_record.data,
                                        '{entryVouchers}',
                                        v_new_entry_vouchers
                                    ),
                                    '{purchasePrice}',
                                    to_jsonb(v_purchase_price)
                                ),
                                updated_at = NOW()
                                WHERE id = v_category_record.data->>'id';

                                v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                                INSERT INTO "CategoryTransAction" (id, data)
                                VALUES (
                                    v_invoice_id || '_U_' || (v_now + v_seq_counter),
                                    jsonb_build_object(
                                        'id', v_invoice_id || '_U_' || (v_now + v_seq_counter),
                                        'categoryId', v_category_record.data->>'id',
                                        'categoryName', v_category_name,
                                        'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                        'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                        'userId', v_user_id,
                                        'userName', v_user_name,
                                        'sessionId', v_session_id,
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'transType', v_trans_type,
                                        'transFrom', v_trans_from,
                                        'date', v_now + v_seq_counter,
                                        'quantityBefore', v_quantity_before,
                                        'quantityAfter', v_quantity_after,
                                        'uid', v_uid,
                                        'uname', v_uname,
                                        'udate', v_udate,
                                        'note', CASE
                                            WHEN v_quantity_diff > 0 THEN 'زيادة كمية'
                                            ELSE 'نقصان كمية'
                                        END
                                    )
                                );
                            END IF;

                        WHEN '5' THEN
                            -- 🔧 تفكيك معادلة الإنتاج (recursive) — فرق الكمية (زيادة أو نقصان)
                            FOR v_comp_record IN
                                SELECT * FROM jsonb_array_elements(
                                    flatten_production_equation(
                                        v_category_id,
                                        v_actual_quantity_diff,
                                        v_pos_id,
                                        v_pos_manager_id,
                                        v_invoice_id || '_U'
                                    )
                                )
                            LOOP
                                v_seq_counter := v_seq_counter + 1;
                                v_current_comp := v_comp_record.value;
                                v_category_id := v_current_comp->>'categoryId';

                                SELECT data INTO v_category_record
                                FROM "Categories"
                                WHERE id = v_category_id;

                                IF NOT FOUND THEN
                                    RAISE NOTICE '⚠️ Production component not found: %, skipping', v_category_id;
                                    CONTINUE;
                                END IF;

                                v_category_name := COALESCE(v_category_record.data->>'ar_name', v_category_id);
                                -- 🔧 الكمية جاهزة من الدالة المساعدة
                                v_quantity_diff := (v_current_comp->>'count')::NUMERIC;
                                v_quantity_before := COALESCE(
                                    (SELECT SUM(COALESCE((value->>'count')::NUMERIC, 0))
                                     FROM jsonb_array_elements(COALESCE(v_category_record.data->'entryVouchers', '[]'::jsonb))),
                                    0
                                );
                                v_last_purchase_price := COALESCE((v_category_record.data->>'purchasePrice')::NUMERIC, 0);

                                v_entry_vouchers := COALESCE(v_category_record.data->'entryVouchers', '[]'::JSONB);
                                v_new_entry_vouchers := update_entry_vouchers(
                                    v_entry_vouchers,
                                    v_quantity_diff,
                                    v_trans_type,
                                    v_current_comp->>'purchasePrice'
                                );
                                v_purchase_price := calculate_weighted_price(v_new_entry_vouchers);

                                IF v_purchase_price = 0 AND v_last_purchase_price > 0 THEN
                                    v_purchase_price := v_last_purchase_price;
                                END IF;

                                UPDATE "Categories"
                                SET data = jsonb_set(
                                    jsonb_set(
                                        v_category_record.data,
                                        '{entryVouchers}',
                                        v_new_entry_vouchers
                                    ),
                                    '{purchasePrice}',
                                    to_jsonb(v_purchase_price)
                                ),
                                updated_at = NOW()
                                WHERE id = v_category_id;

                                v_quantity_after := get_category_quantity(v_new_entry_vouchers);

                                INSERT INTO "CategoryTransAction" (id, data)
                                VALUES (
                                    v_invoice_id || '_U_' || (v_now + v_seq_counter),
                                    jsonb_build_object(
                                        'id', v_invoice_id || '_U_' || (v_now + v_seq_counter),
                                        'categoryId', v_category_id,
                                        'categoryName', v_category_name,
                                        'subItemId', COALESCE(v_category_record.data->>'subItemId', ''),
                                        'mainItemId', COALESCE(v_category_record.data->>'mainItemId', ''),
                                        'userId', v_user_id,
                                        'userName', v_user_name,
                                        'sessionId', v_session_id,
                                        'posId', v_pos_id,
                                        'posManagerId', v_pos_manager_id,
                                        'transType', v_trans_type,
                                        'transFrom', v_trans_from,
                                        'date', v_now + v_seq_counter,
                                        'quantityBefore', v_quantity_before,
                                        'quantityAfter', v_quantity_after,
                                        'uid', v_uid,
                                        'uname', v_uname,
                                        'udate', v_udate,
                                        'note', CASE
                                            WHEN v_quantity_diff > 0 THEN 'زيادة كمية'
                                            ELSE 'نقصان كمية'
                                        END
                                    )
                                );
                            END LOOP;

                        ELSE
                            RAISE NOTICE 'Skipping category type: %', v_category_record.data->>'categoryType';
                    END CASE;
                ELSE
                    v_alerts := v_alerts || jsonb_build_object(
                        'name', 'المادة ' || v_category_id || ' غير موجودة',
                        'type', '3',
                        'posId', v_pos_id,
                        'posManagerId', v_pos_manager_id,
                        'date', v_now + v_seq_counter
                    );
                END IF;
            END IF;
        END LOOP;
    END IF;

    -- =====================================================
    -- 8. إضافة التنبيهات إلى QuantityAlarms
    -- =====================================================
    FOR v_alert_item IN SELECT * FROM jsonb_array_elements(v_alerts)
    LOOP
        v_seq_counter := v_seq_counter + 1;
        INSERT INTO "QuantityAlarms" (id, data)
        VALUES (
            v_invoice_id || '_A_' || (v_now + v_seq_counter),
            jsonb_build_object(
                'id', v_invoice_id || '_A_' || (v_now + v_seq_counter),
                'name', v_alert_item.value->>'name',
                'type', v_alert_item.value->>'type',
                'posId', v_alert_item.value->>'posId',
                'posManagerId', v_alert_item.value->>'posManagerId',
                'date', v_alert_item.value->>'date'
            )
        );
    END LOOP;

    -- =====================================================
    -- 9. إضافة إلى task_queue للمزامنة
    -- =====================================================
   if not p_from_sync then
   INSERT INTO "task_queue" (id, actiontype, collection, doc_id, data, old_data, createdat, issynced, m_id, p_id)
    VALUES (
        public.warehouse_next_queue_id(
            (EXTRACT(EPOCH FROM clock_timestamp()) * 1000)::bigint
        ),
        'update',
        'CashInvoices',
        v_invoice_id,
        p_invoice_data,
        v_old_invoice_data,
        NOW(),
        FALSE,
        v_pos_manager_id,
        v_pos_id
    );
    end if;
    RETURN jsonb_build_object(
        'success', TRUE,
        'invoice_id', v_invoice_id,
        'alerts', v_alerts,
        'message', 'تم تعديل الفاتورة بنجاح'
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', FALSE,
        'error', SQLERRM,
        'message', 'حدث خطأ أثناء تعديل الفاتورة'
    );
END;
$BODY$;



-- FUNCTION: public.update_reservation(jsonb, jsonb)

-- DROP FUNCTION IF EXISTS public.update_reservation(jsonb, jsonb);

CREATE OR REPLACE FUNCTION public.update_reservation(
	p_table_data jsonb,
	p_user_info jsonb)
    RETURNS jsonb
    LANGUAGE 'plpgsql'
    COST 100
    VOLATILE PARALLEL UNSAFE
AS $BODY$
DECLARE
    v_now BIGINT := (EXTRACT(EPOCH FROM NOW()) * 1000)::BIGINT;
    v_table_id TEXT;
    v_pos_id TEXT;
    v_pos_manager_id TEXT;
    v_user_id TEXT;
    v_user_name TEXT;
    v_old_table JSONB;
    v_new_table JSONB;
    v_old_inv_items JSONB;
    v_new_inv_items JSONB;
    v_old_deleted JSONB;
    v_new_deleted JSONB;
    v_old_all_deleted JSONB;
    v_new_all_deleted JSONB;
    v_counter INT := 0;
    v_log_id TEXT;
    v_alerts JSONB := '[]'::JSONB;
    v_booked_by_user_id TEXT;
    v_booked_by_user_name TEXT;
    v_items_changed BOOLEAN := false;
    v_deleted_changed BOOLEAN := false;
    v_discount_changed BOOLEAN := false;
    v_note_changed BOOLEAN := false;
	v_uid TEXT;
	v_uname TEXT;
	v_udate BIGINT;
BEGIN
    -- استخراج البيانات
    v_table_id := p_table_data->>'id';
    v_pos_id := p_user_info->>'posId';
    v_pos_manager_id := p_user_info->>'posManagerId';
    v_user_id := p_user_info->>'userId';
    v_user_name := p_user_info->>'userName';

    v_uid := p_table_data->>'uid';
	v_uname := p_table_data->>'uname';
	v_udate := p_table_data->>'udate';

    -- جلب بيانات الطاولة القديمة
    SELECT data INTO v_old_table
    FROM "HallsTables"
    WHERE id = v_table_id FOR UPDATE;

    IF NOT FOUND THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Table not found',
            'message', 'الطاولة غير موجودة'
        );
    END IF;

    -- التحقق من أن الطاولة محجوزة
    IF (v_old_table->>'available')::boolean = true THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', 'Table is not booked',
            'message', 'الطاولة غير محجوزة'
        );
    END IF;

    -- الحفاظ على المستخدم الأصلي
    v_booked_by_user_id := v_old_table->>'bookedByUserId';
    v_booked_by_user_name := v_old_table->>'bookedByUserName';

    BEGIN

        -- المواد القديمة والجديدة
        v_old_inv_items := COALESCE(v_old_table->'invItems', '[]'::JSONB);
        v_new_inv_items := COALESCE(p_table_data->'invItems', v_old_inv_items);

        v_old_deleted := COALESCE(v_old_table->'deletedInvItems', '[]'::JSONB);
        v_new_deleted := COALESCE(p_table_data->'deletedInvItems', v_old_deleted);

        v_old_all_deleted := COALESCE(v_old_table->'allDeletedInvItems', '[]'::JSONB);
        v_new_all_deleted := COALESCE(p_table_data->'allDeletedInvItems', v_old_all_deleted);

        -- التحقق من وجود تغييرات
        v_items_changed := (v_old_inv_items != v_new_inv_items);
        v_deleted_changed := (v_old_deleted != v_new_deleted);
        v_discount_changed := (
            COALESCE((v_old_table->>'discount')::NUMERIC, 0) != COALESCE((p_table_data->>'discount')::NUMERIC, 0) OR
            COALESCE((v_old_table->>'discountPercent')::BOOLEAN, false) != COALESCE((p_table_data->>'discountPercent')::BOOLEAN, false)
        );
        v_note_changed := (COALESCE(v_old_table->>'note', '') != COALESCE(p_table_data->>'note', ''));

        -- بناء بيانات الطاولة الجديدة
        v_new_table := jsonb_build_object(
            'id', v_table_id,
            'name', COALESCE(p_table_data->>'name', v_old_table->>'name'),
            'posId', v_pos_id,
            'posManagerId', v_pos_manager_id,
            'hallId', COALESCE(p_table_data->>'hallId', v_old_table->>'hallId'),
            'hallName', COALESCE(p_table_data->>'hallName', v_old_table->>'hallName'),
            'available', false,
            'printedBill', CASE WHEN v_items_changed OR v_deleted_changed OR v_discount_changed THEN false
                                ELSE COALESCE((p_table_data->>'printedBill')::boolean,
                                              (v_old_table->>'printedBill')::boolean, false)
                           END,
            'isSync', false,
            'bookedByUserId', v_booked_by_user_id,
            'bookedByUserName', v_booked_by_user_name,
            'note', COALESCE(p_table_data->>'note', v_old_table->>'note'),
            'bookFrom', COALESCE((p_table_data->>'bookFrom')::BIGINT, (v_old_table->>'bookFrom')::BIGINT, v_now),
            'bookTo', COALESCE((p_table_data->>'bookTo')::BIGINT, (v_old_table->>'bookTo')::BIGINT, 0),
            'billNo', COALESCE((p_table_data->>'billNo')::INT, (v_old_table->>'billNo')::INT, 0),
            'bookCount', COALESCE((p_table_data->>'bookCount')::INT, (v_old_table->>'bookCount')::INT, 0),
            'discount', COALESCE((p_table_data->>'discount')::NUMERIC, (v_old_table->>'discount')::NUMERIC, 0),
            'discountPercent', COALESCE((p_table_data->>'discountPercent')::BOOLEAN, (v_old_table->>'discountPercent')::BOOLEAN, false),
            'invItems', v_new_inv_items,
            'deletedInvItems', v_new_deleted,
            'allDeletedInvItems', v_new_all_deleted,
			'uid',v_uid ,
			'uname',v_uname ,
			'udate',v_udate
        );

        -- تحديث الطاولة
        UPDATE "HallsTables"
        SET data = v_new_table,
            updated_at = NOW()
        WHERE id = v_table_id;

        -- =====================================================
        -- تسجيل Logs حسب نوع التغيير
        -- =====================================================

        -- 1. إذا تغيرت المواد (إضافة/تعديل/حذف)
        IF v_items_changed THEN
            v_counter := v_counter + 1;
            v_log_id := v_table_id || '_U_' || v_now || '_' || v_counter;

            -- تحديد نوع التغيير
            IF jsonb_array_length(v_new_inv_items) > jsonb_array_length(v_old_inv_items) THEN
                -- إضافة مواد (type 5)
                INSERT INTO "TableLog" (id, data)
                VALUES (
                    v_log_id,
                    jsonb_build_object(
                        'id', v_log_id,
                        'posId', v_pos_id,
                        'posManagerId', v_pos_manager_id,
                        'tableId', v_table_id,
                        'tableName', v_new_table->>'name',
                        'hallId', v_new_table->>'hallId',
                        'hallName', v_new_table->>'hallName',
                        'billNo', COALESCE((v_new_table->>'billNo')::INT, 0),
                        'orderNo', 0,
                        'bookCount', COALESCE((v_new_table->>'bookCount')::INT, 0),
                        'date', v_now,
                        'type', '5',
                        'transByUserId', v_user_id,
                        'transByUserName', v_user_name,
                        'hallBefore', v_old_table,
                        'hallAfter', v_new_table
                    )
                );
            ELSIF jsonb_array_length(v_new_inv_items) < jsonb_array_length(v_old_inv_items) THEN
                -- حذف مواد (type 7)
                INSERT INTO "TableLog" (id, data)
                VALUES (
                    v_log_id,
                    jsonb_build_object(
                        'id', v_log_id,
                        'posId', v_pos_id,
                        'posManagerId', v_pos_manager_id,
                        'tableId', v_table_id,
                        'tableName', v_new_table->>'name',
                        'hallId', v_new_table->>'hallId',
                        'hallName', v_new_table->>'hallName',
                        'billNo', COALESCE((v_new_table->>'billNo')::INT, 0),
                        'orderNo', 0,
                        'bookCount', COALESCE((v_new_table->>'bookCount')::INT, 0),
                        'date', v_now,
                        'type', '7',
                        'transByUserId', v_user_id,
                        'transByUserName', v_user_name,
                        'hallBefore', v_old_table,
                        'hallAfter', v_new_table
                    )
                );
            ELSE
                -- تعديل مواد (كميات أو أسعار) (type 6)
                INSERT INTO "TableLog" (id, data)
                VALUES (
                    v_log_id,
                    jsonb_build_object(
                        'id', v_log_id,
                        'posId', v_pos_id,
                        'posManagerId', v_pos_manager_id,
                        'tableId', v_table_id,
                        'tableName', v_new_table->>'name',
                        'hallId', v_new_table->>'hallId',
                        'hallName', v_new_table->>'hallName',
                        'billNo', COALESCE((v_new_table->>'billNo')::INT, 0),
                        'orderNo', 0,
                        'bookCount', COALESCE((v_new_table->>'bookCount')::INT, 0),
                        'date', v_now,
                        'type', '6',
                        'transByUserId', v_user_id,
                        'transByUserName', v_user_name,
                        'hallBefore', v_old_table,
                        'hallAfter', v_new_table
                    )
                );
            END IF;
        END IF;

        -- 2. إذا تغيرت المحذوفات
        IF v_deleted_changed THEN
            v_counter := v_counter + 1;
            v_log_id := v_table_id || '_D_' || v_now || '_' || v_counter;

            INSERT INTO "TableLog" (id, data)
            VALUES (
                v_log_id,
                jsonb_build_object(
                    'id', v_log_id,
                    'posId', v_pos_id,
                    'posManagerId', v_pos_manager_id,
                    'tableId', v_table_id,
                    'tableName', v_new_table->>'name',
                    'hallId', v_new_table->>'hallId',
                    'hallName', v_new_table->>'hallName',
                    'billNo', COALESCE((v_new_table->>'billNo')::INT, 0),
                    'orderNo', 0,
                    'bookCount', COALESCE((v_new_table->>'bookCount')::INT, 0),
                    'date', v_now,
                    'type', '7',
                    'transByUserId', v_user_id,
                    'transByUserName', v_user_name,
                    'hallBefore', v_old_table,
                    'hallAfter', v_new_table
                )
            );
        END IF;

        -- 3. إذا تغير الخصم
        IF v_discount_changed THEN
            v_counter := v_counter + 1;
            v_log_id := v_table_id || '_DC_' || v_now || '_' || v_counter;

            INSERT INTO "TableLog" (id, data)
            VALUES (
                v_log_id,
                jsonb_build_object(
                    'id', v_log_id,
                    'posId', v_pos_id,
                    'posManagerId', v_pos_manager_id,
                    'tableId', v_table_id,
                    'tableName', v_new_table->>'name',
                    'hallId', v_new_table->>'hallId',
                    'hallName', v_new_table->>'hallName',
                    'billNo', COALESCE((v_new_table->>'billNo')::INT, 0),
                    'orderNo', 0,
                    'bookCount', COALESCE((v_new_table->>'bookCount')::INT, 0),
                    'date', v_now,
                    'type', '11',
                    'transByUserId', v_user_id,
                    'transByUserName', v_user_name,
                    'hallBefore', v_old_table,
                    'hallAfter', v_new_table
                )
            );
        END IF;

        -- 4. إذا تغيرت الملاحظات
        IF v_note_changed THEN
            v_counter := v_counter + 1;
            v_log_id := v_table_id || '_N_' || v_now || '_' || v_counter;

            INSERT INTO "TableLog" (id, data)
            VALUES (
                v_log_id,
                jsonb_build_object(
                    'id', v_log_id,
                    'posId', v_pos_id,
                    'posManagerId', v_pos_manager_id,
                    'tableId', v_table_id,
                    'tableName', v_new_table->>'name',
                    'hallId', v_new_table->>'hallId',
                    'hallName', v_new_table->>'hallName',
                    'billNo', COALESCE((v_new_table->>'billNo')::INT, 0),
                    'orderNo', 0,
                    'bookCount', COALESCE((v_new_table->>'bookCount')::INT, 0),
                    'date', v_now,
                    'type', '8',
                    'transByUserId', v_user_id,
                    'transByUserName', v_user_name,
                    'hallBefore', v_old_table,
                    'hallAfter', v_new_table
                )
            );
        END IF;

        -- إضافة إلى task_queue للمزامنة
        PERFORM public.queue_hall_table_change(v_now, v_table_id, v_new_table, v_pos_manager_id, v_pos_id);

        RETURN jsonb_build_object(
            'success', true,
            'table_id', v_table_id,
            'alerts', v_alerts,
            'message', 'تم تحديث الحجز بنجاح'
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', SQLERRM,
            'message', 'حدث خطأ أثناء تحديث الحجز'
        );
    END;

END;
$BODY$;




-- table-service-timing.sql
CREATE TABLE IF NOT EXISTS "HallsTables" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS "PointOfSales" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS "TableServiceHistory" (
    id text PRIMARY KEY,
    data jsonb NOT NULL,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE OR REPLACE FUNCTION table_service_has_additions(before_items jsonb, after_items jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    WITH quantities AS (
        SELECT item->>'categoryId' AS category, item->>'barcode' AS barcode,
               item->>'note' AS note, COALESCE(item->'cartItems', '[]') AS options,
               SUM(COALESCE(NULLIF(item->>'quantity', '')::numeric, 0) * direction) AS increase
        FROM (
            SELECT item, 1 AS direction FROM jsonb_array_elements(after_items) AS item
            UNION ALL
            SELECT item, -1 FROM jsonb_array_elements(before_items) AS item
        ) AS changes
        GROUP BY 1, 2, 3, 4
    )
    SELECT EXISTS (SELECT 1 FROM quantities WHERE increase > 0);
$$;

CREATE OR REPLACE FUNCTION track_table_service() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    branch text := NEW.data->>'posId';
    before_data jsonb := CASE WHEN TG_OP = 'UPDATE' THEN OLD.data ELSE '{}'::jsonb END;
    timing jsonb := before_data->'serviceTiming';
    now_ms bigint := (extract(epoch FROM clock_timestamp()) * 1000)::bigint;
    batches jsonb;
    history_id text;
    transferred boolean := false;
BEGIN
    IF COALESCE(NEW.data->>'available', 'true') <> 'false' THEN
        IF timing IS NOT NULL THEN
            history_id := concat_ws(':', before_data->>'posId',
                                    before_data->>'bookCount', timing->>'startedAt');
            UPDATE "TableServiceHistory"
            SET data = data || jsonb_build_object('closedAt', now_ms),
                updated_at = CURRENT_TIMESTAMP
            WHERE id = history_id AND data->>'tableId' = NEW.id;
        END IF;
        NEW.data := NEW.data - 'serviceTiming' - 'serviceDeliveryBatch';
        RETURN NEW;
    END IF;
    IF before_data->>'bookCount' IS DISTINCT FROM NEW.data->>'bookCount'
       OR before_data->>'posId' IS DISTINCT FROM branch THEN
        timing := NULL;
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM "PointOfSales"
        WHERE id = branch AND data->>'trackTableService' = 'true'
    ) THEN
        IF timing IS NOT NULL THEN
            NEW.data := jsonb_set(NEW.data, '{serviceTiming}', timing);
        ELSE
            NEW.data := NEW.data - 'serviceTiming';
        END IF;
        RETURN NEW;
    END IF;
    IF timing IS NULL AND COALESCE(NEW.data->>'bookCount', '0') <> '0' THEN
        SELECT other.data->'serviceTiming' INTO timing
        FROM "HallsTables" AS other
        WHERE other.id <> NEW.id AND other.data->>'posId' = branch
          AND other.data->>'available' = 'false'
          AND other.data->>'bookCount' = NEW.data->>'bookCount'
          AND other.data ? 'serviceTiming'
        LIMIT 1;
        transferred := timing IS NOT NULL;
    END IF;
    IF timing IS NULL THEN
        timing := jsonb_build_object('startedAt', now_ms, 'batches', '[]'::jsonb);
    ELSIF NEW.data->'serviceTiming' IS NOT NULL
          AND COALESCE(NEW.data->>'serviceDeliveryBatch', '') <> '' THEN
        SELECT COALESCE(jsonb_agg(
            CASE WHEN (batch->>'number') = NEW.data->>'serviceDeliveryBatch'
                      AND NOT (batch ? 'deliveredAt')
                 THEN batch || jsonb_build_object('deliveredAt', now_ms)
                 ELSE batch END ORDER BY position), '[]')
        INTO batches
        FROM jsonb_array_elements(timing->'batches') WITH ORDINALITY AS entries(batch, position);
        timing := jsonb_set(timing, '{batches}', batches);
    END IF;
    NEW.data := NEW.data - 'serviceDeliveryBatch';
    batches := timing->'batches';
    IF NOT transferred AND table_service_has_additions(
        CASE WHEN before_data->>'available' = 'false'
                  AND before_data->>'bookCount' = NEW.data->>'bookCount'
             THEN COALESCE(NULLIF(before_data->'invItems', 'null'), '[]') ELSE '[]' END,
        COALESCE(NULLIF(NEW.data->'invItems', 'null'), '[]')
    ) THEN
        timing := jsonb_set(timing, '{batches}', batches || jsonb_build_array(
            jsonb_build_object('number', jsonb_array_length(batches) + 1, 'sentAt', now_ms)
        ));
    END IF;
    NEW.data := jsonb_set(NEW.data, '{serviceTiming}', timing);
    history_id := concat_ws(':', branch, NEW.data->>'bookCount', timing->>'startedAt');
    INSERT INTO "TableServiceHistory" (id, data)
    VALUES (history_id, timing || jsonb_build_object(
        'id', history_id, 'posId', branch, 'posManagerId', NEW.data->>'posManagerId',
        'tableId', NEW.id, 'tableName', NEW.data->>'name', 'hallId', NEW.data->>'hallId',
        'hallName', NEW.data->>'hallName', 'bookCount', NEW.data->'bookCount'))
    ON CONFLICT (id) DO UPDATE SET data = EXCLUDED.data, updated_at = CURRENT_TIMESTAMP;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS track_table_service ON "HallsTables";
CREATE TRIGGER track_table_service
BEFORE INSERT OR UPDATE OF data ON "HallsTables"
FOR EACH ROW EXECUTE FUNCTION track_table_service();

-- sync-journal.sql
CREATE TABLE IF NOT EXISTS sync_outbox (
    sequence_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    manager_id text NOT NULL,
    branch_id text NOT NULL,
    operation_id uuid NOT NULL UNIQUE,
    collection text NOT NULL,
    document_id text NOT NULL,
    action text NOT NULL CHECK (action IN ('set', 'update', 'delete')),
    before_data jsonb,
    after_data jsonb,
    queued_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX IF NOT EXISTS sync_outbox_branch_sequence
    ON sync_outbox (manager_id, branch_id, sequence_id);

CREATE TABLE IF NOT EXISTS sync_receipts (
    source_id uuid NOT NULL,
    operation_id uuid NOT NULL,
    envelope jsonb NOT NULL,
    status text NOT NULL CHECK (status IN ('applied', 'conflict')),
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (source_id, operation_id)
);

-- The source must call this in the transaction that commits the document.
CREATE OR REPLACE FUNCTION sync_enqueue(
    p_manager text, p_branch text, p_operation uuid,
    p_collection text, p_document text, p_action text,
    p_before jsonb, p_after jsonb, p_from_sync boolean DEFAULT false
) RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE
    v_sequence bigint;
BEGIN
    IF p_from_sync IS TRUE THEN
        RETURN NULL;
    END IF;
    IF NULLIF(p_manager, '') IS NULL OR NULLIF(p_branch, '') IS NULL
       OR NULLIF(p_collection, '') IS NULL OR NULLIF(p_document, '') IS NULL THEN
        RAISE EXCEPTION 'Sync entry requires manager, branch, collection and document';
    END IF;
    IF p_action IS NULL OR p_action NOT IN ('set', 'update', 'delete')
       OR (p_action = 'delete' AND p_after IS NOT NULL)
       OR (p_action <> 'delete' AND jsonb_typeof(p_after) IS DISTINCT FROM 'object') THEN
        RAISE EXCEPTION 'Invalid sync action or document';
    END IF;

    -- Allocate sequence numbers in commit order within each branch.
    PERFORM pg_advisory_xact_lock(hashtext(p_manager), hashtext(p_branch));
    INSERT INTO sync_outbox (
        manager_id, branch_id, operation_id, collection, document_id,
        action, before_data, after_data
    ) VALUES (
        p_manager, p_branch, p_operation, p_collection, p_document,
        p_action, p_before, p_after
    )
    ON CONFLICT (operation_id) DO NOTHING
    RETURNING sequence_id INTO v_sequence;

    IF v_sequence IS NULL THEN
        SELECT sequence_id INTO v_sequence FROM sync_outbox
        WHERE operation_id = p_operation
          AND (manager_id, branch_id, collection, document_id, action) =
              (p_manager, p_branch, p_collection, p_document, p_action)
          AND before_data IS NOT DISTINCT FROM p_before
          AND after_data IS NOT DISTINCT FROM p_after;
        IF v_sequence IS NULL THEN
            RAISE EXCEPTION 'Sync operation ID reused for a different change';
        END IF;
    END IF;
    RETURN v_sequence;
END;
$$;

-- Initial consumer for catalog documents. Financial movements need their own
-- transactional applier, with the same receipt contract.
CREATE OR REPLACE FUNCTION sync_apply_catalog_change(
    p_source uuid, p_operation uuid, p_manager text, p_branch text,
    p_document text, p_action text, p_before jsonb, p_after jsonb
) RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    v_envelope jsonb;
    v_receipt sync_receipts%ROWTYPE;
    v_current jsonb;
    v_status text;
BEGIN
    IF p_source IS NULL OR p_operation IS NULL
       OR NULLIF(p_manager, '') IS NULL OR NULLIF(p_branch, '') IS NULL
       OR NULLIF(p_document, '') IS NULL THEN
        RAISE EXCEPTION 'Invalid catalog sync scope';
    END IF;
    IF p_action IS NULL OR p_action NOT IN ('set', 'update', 'delete')
       OR (p_action = 'delete' AND (p_after IS NOT NULL OR p_before IS NULL))
       OR (p_action = 'update' AND p_before IS NULL)
       OR (p_action <> 'delete' AND jsonb_typeof(p_after) IS DISTINCT FROM 'object') THEN
        RAISE EXCEPTION 'Invalid catalog sync action';
    END IF;
    IF EXISTS (
        SELECT 1 FROM (VALUES (p_before), (p_after)) AS snapshots(document)
        WHERE document IS NOT NULL AND (
            COALESCE(document->>'posManagerId', document->>'m_id') IS DISTINCT FROM p_manager
            OR COALESCE(document->>'posId', document->>'p_id') IS DISTINCT FROM p_branch
            OR document->>'id' IS DISTINCT FROM p_document
        )
    ) THEN
        RAISE EXCEPTION 'Catalog sync snapshot does not match scope';
    END IF;

    v_envelope := jsonb_build_object(
        'manager', p_manager, 'branch', p_branch, 'collection', 'Categories',
        'document', p_document, 'action', p_action, 'before', p_before, 'after', p_after
    );
    PERFORM pg_advisory_xact_lock(hashtextextended(p_source::text || ':' || p_operation::text, 0));
    SELECT * INTO v_receipt FROM sync_receipts
    WHERE source_id = p_source AND operation_id = p_operation;
    IF FOUND THEN
        IF v_receipt.envelope IS DISTINCT FROM v_envelope THEN
            RAISE EXCEPTION 'Sync operation ID reused for a different change';
        END IF;
        RETURN v_receipt.status;
    END IF;

    SELECT data INTO v_current FROM public."Categories"
    WHERE id = p_document FOR UPDATE;

    IF v_current IS NOT DISTINCT FROM p_after THEN
        v_status := 'applied';
    ELSIF v_current IS DISTINCT FROM p_before THEN
        v_status := 'conflict';
    ELSIF p_action = 'delete' THEN
        DELETE FROM public."Categories" WHERE id = p_document;
        v_status := 'applied';
    ELSIF v_current IS NULL THEN
        INSERT INTO public."Categories" (id, data)
        VALUES (p_document, p_after)
        ON CONFLICT (id) DO NOTHING;
        v_status := CASE WHEN FOUND THEN 'applied' ELSE 'conflict' END;
    ELSE
        UPDATE public."Categories" SET data = p_after, updated_at = CURRENT_TIMESTAMP
        WHERE id = p_document;
        v_status := 'applied';
    END IF;

    INSERT INTO sync_receipts (source_id, operation_id, envelope, status)
    VALUES (p_source, p_operation, v_envelope, v_status);
    RETURN v_status;
END;
$$;

REVOKE EXECUTE ON FUNCTION sync_apply_catalog_change(uuid, uuid, text, text, text, text, jsonb, jsonb) FROM PUBLIC;

-- sync-invoice-create.sql
CREATE TABLE IF NOT EXISTS sync_invoice_creates (
    invoice_id text PRIMARY KEY,
    invoice_data jsonb NOT NULL,
    recorded_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE OR REPLACE FUNCTION sync_create_cash_invoice(p_invoice jsonb)
RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    invoice_id_to_apply text := NULLIF(p_invoice->>'id', '');
    original_invoice jsonb;
    outcome jsonb;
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
    IF FOUND THEN
        IF original_invoice = p_invoice THEN
            RETURN jsonb_build_object('success', true, 'invoice_id', invoice_id_to_apply);
        END IF;
        RETURN jsonb_build_object('success', false, 'message',
            'تعارض في نسخة إنشاء الفاتورة. يلزم مطابقة السجل قبل إعادة المحاولة.');
    END IF;

    -- Serializes existence check with ordinary invoice INSERT/UPDATE writers.
    LOCK TABLE public."CashInvoices" IN SHARE ROW EXCLUSIVE MODE;
    IF EXISTS (SELECT 1 FROM public."CashInvoices" WHERE id = invoice_id_to_apply) THEN
        RETURN jsonb_build_object('success', false, 'message',
            'الفاتورة موجودة مسبقاً بدون تأكيد استيراد. يلزم مطابقة السجل.');
    END IF;

    outcome := public.create_invoice(
        p_invoice,
        p_invoice->'cartItems',
        jsonb_build_object(
            'pointOfSaleId', p_invoice->>'posId',
            'posManagerId', p_invoice->>'posManagerId',
            'id', p_invoice->>'userId',
            'name', p_invoice->>'userName',
            'sessionId', p_invoice->>'sessionId'
        ),
        false, true, true
    );
    IF outcome->>'success' IS DISTINCT FROM 'true' THEN
        RAISE EXCEPTION 'Invoice import failed: %', outcome->>'message';
    END IF;

    -- Copy the source document verbatim so rebuilds cannot change business fields.
    UPDATE public."CashInvoices"
    SET data = p_invoice, updated_at = CURRENT_TIMESTAMP
    WHERE id = invoice_id_to_apply;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Invoice import did not write the original invoice ID';
    END IF;

    INSERT INTO sync_invoice_creates(invoice_id, invoice_data)
    VALUES (invoice_id_to_apply, p_invoice);
    RETURN jsonb_build_object('success', true, 'invoice_id', invoice_id_to_apply);
END;
$$;

REVOKE EXECUTE ON FUNCTION sync_create_cash_invoice(jsonb) FROM PUBLIC;

-- sync-invoice-change.sql
CREATE TABLE IF NOT EXISTS sync_invoice_changes (
    manager_id text NOT NULL,
    branch_id text NOT NULL,
    task_id bigint NOT NULL,
    envelope jsonb NOT NULL,
    PRIMARY KEY (manager_id, branch_id, task_id)
);

CREATE OR REPLACE FUNCTION sync_change_cash_invoice(
    p_task bigint, p_manager text, p_branch text, p_id text,
    p_action text, p_before jsonb, p_after jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    receipt jsonb;
    current_invoice jsonb;
    outcome jsonb;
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

    IF EXISTS (
        SELECT 1 FROM (VALUES (p_before), (p_after)) AS snapshots(doc)
        WHERE doc IS NOT NULL AND (
            doc->>'id' IS DISTINCT FROM p_id OR
            doc->>'posManagerId' IS DISTINCT FROM p_manager OR
            doc->>'posId' IS DISTINCT FROM p_branch
        )
    ) THEN
        RETURN jsonb_build_object('success', false, 'message', 'حركة الفاتورة غير مطابقة للفرع.');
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
    IF current_invoice IS DISTINCT FROM p_before
       AND NOT (p_action = 'delete' AND current_invoice IS NULL) THEN
        RETURN jsonb_build_object('success', false, 'message', 'الفاتورة تغيرت أو يلزم مطابقة نسختها السابقة.');
    END IF;

    IF p_action = 'delete' THEN
        -- Physical deletion mirrors the existing source action. Financial
        -- reversals are invoice updates, and must pass through update_invoice.
        DELETE FROM public."CashInvoices" WHERE id = p_id;
    ELSE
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
            RAISE EXCEPTION 'Invoice update failed: %', outcome->>'message';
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

-- sync-shared-documents.sql
CREATE TABLE IF NOT EXISTS shared_sync_receipts (
    manager_id text NOT NULL,
    branch_id text NOT NULL,
    task_id bigint NOT NULL,
    envelope jsonb NOT NULL,
    PRIMARY KEY (manager_id, branch_id, task_id)
);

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
        'changeVoucherCount', 'hallBookCount', 'orderNo', 'reportNo'
    ];
BEGIN
    IF collection_name IS NULL OR collection_name NOT IN (
        'InstallmentPlans', 'InstallmentItems', 'AttendanceEvents', 'Leaves',
        'DeliveryMethodsPrices', 'MainItemsOptions', 'ExpensesNames',
        'POS_settings', 'IncomingCalls', 'TableServiceHistory'
    ) OR NULLIF(manager, '') IS NULL OR NULLIF(branch, '') IS NULL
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

    IF action = 'delete' THEN
        IF current_doc IS NOT NULL AND current_doc IS DISTINCT FROM COALESCE(previous, incoming) THEN
            RETURN jsonb_build_object('status','conflict','detail','Document changed since deletion');
        END IF;
        saved := NULL;
    ELSIF collection_name = 'POS_settings' AND current_doc IS NOT NULL THEN
        saved := current_doc;
        FOR field, value IN SELECT key, entry FROM jsonb_each(incoming) AS entries(key, entry) LOOP
            IF field = ANY(counters) THEN
                saved := jsonb_set(saved, ARRAY[field], to_jsonb(GREATEST(
                    (current_doc->>field)::bigint, (value #>> '{}')::bigint
                )));
            ELSIF previous IS NOT NULL AND previous->field IS DISTINCT FROM value THEN
                IF current_doc->field IS DISTINCT FROM previous->field
                    AND current_doc->field IS DISTINCT FROM value THEN
                    RETURN jsonb_build_object('status','conflict','detail','Store settings changed on both ends');
                END IF;
                saved := jsonb_set(saved, ARRAY[field], value);
            ELSIF previous IS NULL AND current_doc->field IS DISTINCT FROM value THEN
                RETURN jsonb_build_object('status','conflict','detail','Store settings require an original snapshot');
            END IF;
        END LOOP;
    ELSIF current_doc IS NOT DISTINCT FROM incoming
          OR current_doc IS NOT DISTINCT FROM previous THEN
        saved := incoming;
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

-- Service history is also written by PostgreSQL, outside the HiveFire API.
CREATE TABLE IF NOT EXISTS "TableServiceHistory" (
    id text PRIMARY KEY, data jsonb NOT NULL, updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE OR REPLACE FUNCTION queue_table_service_history()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    task bigint := floor(extract(epoch FROM clock_timestamp()) * 1000);
    prior jsonb := CASE WHEN TG_OP = 'UPDATE' THEN OLD.data END;
BEGIN
    IF current_setting('magic_pos.from_sync', true) = 'true'
       OR (TG_OP = 'UPDATE' AND prior IS NOT DISTINCT FROM NEW.data) THEN
        RETURN NEW;
    END IF;
    LOOP
        INSERT INTO public.task_queue
            (id, actiontype, collection, doc_id, data, old_data, createdat, issynced, m_id, p_id)
        VALUES
            (task, CASE WHEN prior IS NULL THEN 'set' ELSE 'update' END,
             'TableServiceHistory', NEW.id, NEW.data, prior, CURRENT_TIMESTAMP, false,
             NEW.data->>'posManagerId', NEW.data->>'posId')
        ON CONFLICT (id) DO NOTHING;
        EXIT WHEN FOUND;
        task := task + 1;
    END LOOP;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS queue_table_service_history ON "TableServiceHistory";
CREATE TRIGGER queue_table_service_history AFTER INSERT OR UPDATE OF data
ON "TableServiceHistory" FOR EACH ROW EXECUTE FUNCTION queue_table_service_history();



-- Use the same queue structure as the unified MagicPOS migration.
CREATE TABLE IF NOT EXISTS public.task_queue (
    id bigint PRIMARY KEY,
    actiontype text NOT NULL,
    collection text NOT NULL,
    doc_id text NOT NULL,
    data jsonb,
    createdat timestamptz NOT NULL
);

ALTER TABLE public.task_queue
    ADD COLUMN IF NOT EXISTS issynced boolean DEFAULT false,
    ADD COLUMN IF NOT EXISTS m_id text,
    ADD COLUMN IF NOT EXISTS p_id text,
    ADD COLUMN IF NOT EXISTS old_data jsonb,
    ADD COLUMN IF NOT EXISTS user_id text,
    ADD COLUMN IF NOT EXISTS ip_address inet;

-- The caller holds this lock until the queue rows and their business changes commit.
CREATE OR REPLACE FUNCTION public.warehouse_next_queue_id(p_now bigint)
RETURNS bigint
LANGUAGE plpgsql
AS $$
DECLARE
    v_last bigint;
BEGIN
    LOCK TABLE public.task_queue IN SHARE ROW EXCLUSIVE MODE;
    SELECT COALESCE(MAX(id), 0) INTO v_last FROM public.task_queue;
    RETURN GREATEST(p_now, v_last + 1);
END;
$$;

CREATE TABLE IF NOT EXISTS public."CategoryTransAction" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS idx_category_movement_item_scope
    ON public."CategoryTransAction" (
        (data->>'posManagerId'), (data->>'posId'), (data->>'categoryId')
    );

CREATE TABLE IF NOT EXISTS public."WarehouseStockCounts" (
    id text PRIMARY KEY,
    data jsonb NOT NULL,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS public."WarehouseProductions" (
    id text PRIMARY KEY,
    data jsonb NOT NULL,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS public."Stocks" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE UNIQUE INDEX IF NOT EXISTS idx_stocks_one_main_warehouse
    ON public."Stocks" ((data->>'posManagerId'))
    WHERE data->>'isMainWarehouse' = 'true';

CREATE OR REPLACE FUNCTION public.warehouse_decimal(p_value text)
RETURNS numeric LANGUAGE sql IMMUTABLE STRICT AS $$
    SELECT CASE WHEN p_value ~ '^[+-]?[0-9]{1,18}(\.[0-9]{1,18})?$'
                THEN p_value::numeric END;
$$;

CREATE OR REPLACE FUNCTION public.warehouse_lots(p_data jsonb)
RETURNS TABLE(quantity numeric, inventory_value numeric)
LANGUAGE sql IMMUTABLE AS $$
    WITH lots AS (
        SELECT public.warehouse_decimal(lot->>'count') AS units,
               public.warehouse_decimal(lot->>'price') AS unit_cost
        FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_data->'entryVouchers') = 'array'
             THEN p_data->'entryVouchers' ELSE '[]'::jsonb END) lot
    )
    SELECT CASE WHEN count(*) FILTER (WHERE units IS NULL) = 0
                THEN COALESCE(sum(units), 0) END,
           CASE WHEN count(*) FILTER (WHERE units IS NULL OR units < 0 OR
                     (units > 0 AND (unit_cost IS NULL OR unit_cost <= 0))) = 0
                THEN COALESCE(sum(units * unit_cost), 0) END
    FROM lots;
$$;

CREATE OR REPLACE FUNCTION public.warehouse_unit_cost(p_category jsonb)
RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT CASE WHEN quantity > 0 THEN inventory_value / quantity END
    FROM public.warehouse_lots(p_category);
$$;

-- Mirrors the positive-lot order used by update_entry_vouchers for sales.
CREATE OR REPLACE FUNCTION public.warehouse_sale_fifo(p_data jsonb, p_skip numeric, p_units numeric)
RETURNS TABLE(lots jsonb, cost numeric)
LANGUAGE sql IMMUTABLE AS $$
    WITH batches AS (
        SELECT lot, ord, public.warehouse_decimal(lot->>'count') AS units,
               public.warehouse_decimal(lot->>'price') AS unit_cost
        FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_data->'entryVouchers') = 'array'
            THEN p_data->'entryVouchers' ELSE '[]'::jsonb END) WITH ORDINALITY v(lot, ord)
    ), positions AS (
        SELECT *, sum(units) OVER (ORDER BY ord) AS finish FROM batches WHERE units > 0
    ), withdrawn AS (
        SELECT *, least(finish, p_skip + p_units) - greatest(finish - units, p_skip) AS taken
        FROM positions
    )
    SELECT COALESCE(jsonb_agg(lot || jsonb_build_object('count', taken) ORDER BY ord), '[]'),
           CASE WHEN sum(taken) = p_units
                  AND bool_and(unit_cost IS NOT NULL AND unit_cost > 0)
                  AND NOT EXISTS (SELECT 1 FROM batches WHERE units IS NULL OR units < 0)
                THEN sum(taken * unit_cost) END
    FROM withdrawn WHERE taken > 0;
$$;

CREATE OR REPLACE FUNCTION public.warehouse_sale_snapshot()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    line jsonb;
    material jsonb;
    units numeric;
    cost numeric;
    location record;
    consumed_component record;
    allocation record;
    allocation_lots jsonb;
    offsets jsonb := '{}';
    line_cost numeric;
    offset_units numeric;
    component_units numeric;
    has_tracked boolean;
    simple_invoice boolean;
    items jsonb := '[]';
    manager_id text := NEW.data->>'posManagerId';
    branch_id text := NEW.data->>'posId';
BEGIN
    IF current_setting('magic_pos.warehouse_import', true) = 'on' THEN
        RETURN NEW;
    END IF;
    NEW.data := NEW.data - 'warehouseCosts' - 'warehouseTenderCopy';
    IF current_setting('magic_pos.warehouse_tender_copy', true) = 'on' THEN
        NEW.data := NEW.data || '{"warehouseTenderCopy":true}'::jsonb;
    ELSIF TG_OP = 'UPDATE' AND OLD.data->>'warehouseTenderCopy' = 'true' THEN
        NEW.data := NEW.data || '{"warehouseTenderCopy":true}'::jsonb;
    END IF;
    IF NEW.data->>'type' NOT IN ('1', '4', '5', '6', '7', '8', '9', '10') OR
            COALESCE(NEW.data->>'type', '') = '' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' AND OLD.data->>'type' IN ('1', '4', '5', '6', '7', '8', '9', '10') THEN
        IF OLD.data->'cartItems' = NEW.data->'cartItems' AND OLD.data ? 'warehouseCosts'
           AND OLD.data->>'posManagerId' = manager_id AND OLD.data->>'posId' = branch_id THEN
            NEW.data := jsonb_set(NEW.data, '{warehouseCosts}', OLD.data->'warehouseCosts');
        END IF;
        RETURN NEW;
    END IF;
    IF current_setting('magic_pos.warehouse_capture', true) IS DISTINCT FROM 'on'
       OR jsonb_typeof(NEW.data->'cartItems') IS DISTINCT FROM 'array' THEN
        RETURN NEW;
    END IF;
    -- Serialize against transfer and production before reading tracked lots.
    -- Complex recipes and linked items still use the legacy snapshot paths.
    SELECT NOT EXISTS (
        SELECT 1 FROM jsonb_array_elements(NEW.data->'cartItems') AS sold(item)
        JOIN public."Categories" catalog_material ON catalog_material.id = sold.item->>'categoryId'
        WHERE catalog_material.data->>'categoryType' = '4' OR EXISTS (
            SELECT 1
            FROM jsonb_array_elements(CASE WHEN jsonb_typeof(catalog_material.data->'productionEquation') = 'array'
                THEN catalog_material.data->'productionEquation' ELSE '[]'::jsonb END) ingredient
            JOIN public."Categories" child ON child.id = ingredient->>'categoryId'
            WHERE child.data->>'categoryType' = '5'
        )
    ) INTO simple_invoice;

    IF simple_invoice THEN
        PERFORM category.id FROM public."Categories" category
        WHERE category.data->>'posManagerId' = manager_id AND category.data->>'posId' = branch_id
          AND (category.data->>'tracksProductionLots' = 'true'
               OR (category.data->'entryVouchers') @? '$[*].productionId')
          AND category.id IN (
              SELECT sold.item->>'categoryId' FROM jsonb_array_elements(NEW.data->'cartItems') AS sold(item)
              UNION
              SELECT ingredient->>'categoryId' FROM jsonb_array_elements(NEW.data->'cartItems') AS sold(item)
              JOIN public."Categories" recipe ON recipe.id = sold.item->>'categoryId'
              CROSS JOIN LATERAL jsonb_array_elements(CASE
                  WHEN recipe.data->>'categoryType' = '5' AND jsonb_typeof(recipe.data->'productionEquation') = 'array'
                  THEN recipe.data->'productionEquation' ELSE '[]'::jsonb END) ingredient
          )
        ORDER BY category.id FOR UPDATE;
    END IF;
    FOR line IN SELECT value FROM jsonb_array_elements(NEW.data->'cartItems') LOOP
        SELECT data INTO material FROM public."Categories"
        WHERE id = line->>'categoryId' AND data->>'posManagerId' = manager_id
          AND data->>'posId' = branch_id;
        units := public.warehouse_decimal(line->>'quantity');
        IF line->>'isPackage' = 'true' THEN
            units := units * public.warehouse_decimal(material->>'packageItemsQuantity');
        END IF;
        cost := NULL;
        IF units > 0 AND material IS NOT NULL AND
           jsonb_array_length(CASE WHEN jsonb_typeof(line->'cartItems') = 'array'
                                   THEN line->'cartItems' ELSE '[]'::jsonb END) = 0 THEN
            IF material->>'categoryType' = '5' THEN
                SELECT count(*) AS ingredient_count,
                       count(component_cost * component_quantity) AS known,
                       sum(component_cost * component_quantity) AS unit_cost
                INTO location
                FROM jsonb_array_elements(CASE WHEN jsonb_typeof(material->'productionEquation') = 'array'
                        THEN material->'productionEquation' ELSE '[]'::jsonb END) component
                LEFT JOIN LATERAL (
                    SELECT public.warehouse_unit_cost(c.data) AS component_cost,
                           CASE WHEN public.warehouse_decimal(component->>'count') > 0
                                THEN public.warehouse_decimal(component->>'count') END AS component_quantity
                    FROM public."Categories" c
                    WHERE c.id = component->>'categoryId' AND c.data->>'posManagerId' = manager_id
                      AND c.data->>'posId' = branch_id AND c.data->>'categoryType' <> '5'
                ) ingredient ON true;
                IF location.ingredient_count > 0 AND location.ingredient_count = location.known THEN
                    cost := location.unit_cost;
                END IF;
            ELSE
                cost := public.warehouse_unit_cost(material);
            END IF;
        END IF;
        allocation_lots := '[]';
        line_cost := 0;
        has_tracked := false;
        IF simple_invoice AND units > 0 AND material->>'categoryType' IN ('3', '5') THEN
            FOR consumed_component IN
                SELECT ingredient->>'categoryId' AS id,
                       public.warehouse_decimal(ingredient->>'count') *
                           public.warehouse_decimal(line->>'quantity') AS qty,
                       category.data
                FROM jsonb_array_elements(CASE
                    WHEN material->>'categoryType' = '5' AND jsonb_typeof(material->'productionEquation') = 'array'
                    THEN material->'productionEquation' ELSE '[]'::jsonb END) ingredient
                LEFT JOIN public."Categories" category ON category.id = ingredient->>'categoryId'
                    AND category.data->>'posManagerId' = manager_id AND category.data->>'posId' = branch_id
                UNION ALL
                SELECT line->>'categoryId', units, material WHERE material->>'categoryType' = '3'
            LOOP
                component_units := consumed_component.qty;
                IF component_units IS NULL OR component_units <= 0 OR consumed_component.data IS NULL THEN
                    line_cost := NULL;
                    CONTINUE;
                END IF;
                IF consumed_component.data->>'tracksProductionLots' = 'true' OR
                   (consumed_component.data->'entryVouchers') @? '$[*].productionId' THEN
                    has_tracked := true;
                    offset_units := COALESCE(public.warehouse_decimal(offsets->>consumed_component.id), 0);
                    SELECT * INTO allocation FROM public.warehouse_sale_fifo(
                        consumed_component.data, offset_units, component_units);
                    offsets := jsonb_set(offsets, ARRAY[consumed_component.id], to_jsonb(offset_units + component_units));
                    line_cost := line_cost + allocation.cost;
                    allocation_lots := allocation_lots || jsonb_build_array(
                        jsonb_build_object('categoryId', consumed_component.id, 'lots', allocation.lots));
                ELSE
                    line_cost := line_cost + component_units * public.warehouse_unit_cost(consumed_component.data);
                END IF;
            END LOOP;
        END IF;
        items := items || jsonb_build_array(jsonb_build_object(
            'stockId', material->>'stockId',
            'cost', CASE WHEN has_tracked THEN round(line_cost, 9) ELSE round(cost * units, 9) END
        ) || CASE WHEN has_tracked THEN jsonb_build_object('productionAllocations', allocation_lots)
                  ELSE '{}'::jsonb END);
    END LOOP;
    NEW.data := jsonb_set(NEW.data, '{warehouseCosts}', items);
    RETURN NEW;
END;
$$;

CREATE TABLE IF NOT EXISTS public."CashInvoices" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

CREATE TABLE IF NOT EXISTS public."SplitInvoiceOperations" (
    id text PRIMARY KEY,
    data jsonb,
    updated_at timestamp DEFAULT CURRENT_TIMESTAMP
);

DROP TRIGGER IF EXISTS warehouse_sale_snapshot_trigger ON public."CashInvoices";
CREATE TRIGGER warehouse_sale_snapshot_trigger
BEFORE INSERT OR UPDATE OF data ON public."CashInvoices"
FOR EACH ROW EXECUTE FUNCTION public.warehouse_sale_snapshot();

CREATE TABLE IF NOT EXISTS public.shared_sync_receipts (
    manager_id text NOT NULL, branch_id text NOT NULL, task_id bigint NOT NULL,
    envelope jsonb NOT NULL, PRIMARY KEY (manager_id, branch_id, task_id)
);

-- Warehouse documents may have moved on at the destination (a sale, or another
-- edit) between two synchronisations. Apply only what the source changed.
CREATE OR REPLACE FUNCTION public.warehouse_lots_balance(lots jsonb)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(SUM(COALESCE(NULLIF(lot->>'count', ''), '0')::numeric), 0)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(lots) = 'array' THEN lots ELSE '[]'::jsonb END) AS lot;
$$;

CREATE OR REPLACE FUNCTION public.merge_warehouse_document(
    collection_name text, current_doc jsonb, incoming jsonb, previous jsonb
) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE
    saved jsonb := current_doc;
    field text;
    value jsonb;
    lots jsonb;
    delta numeric;
    pending numeric;
    available numeric;
    balance numeric;
    lot jsonb;
    kept jsonb := '[]';
BEGIN
    -- An approved voucher never returns to a draft through a late change.
    IF collection_name = 'StockVouchers' AND current_doc->>'approved' = 'true'
       AND COALESCE(incoming->>'approved', '') <> 'true' THEN
        RETURN current_doc;
    END IF;
    FOR field, value IN SELECT key, entry FROM jsonb_each(incoming) AS entries(key, entry) LOOP
        IF previous IS NOT NULL AND previous->field IS NOT DISTINCT FROM value THEN
            CONTINUE;
        END IF;
        IF collection_name <> 'Categories' OR field <> 'entryVouchers' THEN
            saved := jsonb_set(saved, ARRAY[field], value);
            CONTINUE;
        END IF;
        lots := CASE WHEN jsonb_typeof(current_doc->field) = 'array' THEN current_doc->field ELSE '[]'::jsonb END;
        IF previous IS NULL OR lots = COALESCE(NULLIF(previous->field, 'null'), '[]') THEN
            saved := jsonb_set(saved, ARRAY[field], value);
            CONTINUE;
        END IF;
        delta := warehouse_lots_balance(value) - warehouse_lots_balance(previous->field);
        balance := warehouse_lots_balance(lots);
        IF delta = 0 THEN
            CONTINUE;
        ELSIF delta > 0 THEN
            -- The newest source lot carries the price and expiry of the addition.
            lot := COALESCE(value->-1, '{}');
            IF balance < 0 THEN
                lots := '[]';
                delta := balance + delta;
            END IF;
            IF delta <> 0 THEN
                lots := lots || jsonb_build_array(lot || jsonb_build_object('count', delta));
            END IF;
        ELSE
            pending := -delta;
            FOR lot IN SELECT entry FROM jsonb_array_elements(lots) AS entries(entry) LOOP
                available := GREATEST(COALESCE(NULLIF(lot->>'count', ''), '0')::numeric, 0);
                IF pending > 0 AND available > 0 THEN
                    IF available <= pending THEN
                        pending := pending - available;
                        CONTINUE;
                    END IF;
                    lot := jsonb_set(lot, '{count}', to_jsonb(available - pending));
                    pending := 0;
                END IF;
                kept := kept || jsonb_build_array(lot);
            END LOOP;
            IF pending > 0 THEN
                lot := COALESCE(lots->-1, '{}');
                kept := jsonb_build_array(lot || jsonb_build_object(
                    'count', warehouse_lots_balance(kept) - pending));
            END IF;
            lots := kept;
        END IF;
        saved := jsonb_set(saved, ARRAY[field], lots);
    END LOOP;
    RETURN saved;
END;
$$;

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

CREATE OR REPLACE FUNCTION public.warehouse_queue_invoice_costs()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    stored jsonb;
BEGIN
    IF NEW.collection = 'CashInvoices' AND NEW.actiontype IN ('set', 'update') THEN
        SELECT data INTO stored FROM public."CashInvoices" WHERE id = NEW.doc_id;
        IF stored->'cartItems' IS NOT DISTINCT FROM NEW.data->'cartItems' THEN
            IF stored ? 'warehouseCosts' THEN
                NEW.data := jsonb_set(NEW.data, '{warehouseCosts}', stored->'warehouseCosts');
            END IF;
            IF stored ? 'warehouseTenderCopy' THEN
                NEW.data := jsonb_set(NEW.data, '{warehouseTenderCopy}', stored->'warehouseTenderCopy');
            END IF;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS warehouse_queue_invoice_costs_trigger ON public.task_queue;
CREATE TRIGGER warehouse_queue_invoice_costs_trigger BEFORE INSERT ON public.task_queue
FOR EACH ROW EXECUTE FUNCTION public.warehouse_queue_invoice_costs();

-- Customer QR table orders
CREATE TABLE IF NOT EXISTS public.customer_table_sessions (
    table_id text PRIMARY KEY,
    session_id uuid NOT NULL UNIQUE,
    manager_id text NOT NULL,
    branch_id text NOT NULL,
    code_digest text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    table_version timestamptz NOT NULL,
    failed_attempts integer NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS public.customer_table_orders (
    request_id uuid PRIMARY KEY,
    session_id uuid NOT NULL,
    table_id text NOT NULL,
    manager_id text NOT NULL,
    branch_id text NOT NULL,
    items jsonb NOT NULL,
    total_mills bigint NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp()
);

CREATE INDEX IF NOT EXISTS customer_table_orders_branch_idx
    ON public.customer_table_orders (manager_id, branch_id, created_at);

ALTER TABLE public.customer_table_orders
    ADD COLUMN IF NOT EXISTS status text NOT NULL DEFAULT 'pending',
    ADD COLUMN IF NOT EXISTS decision_at timestamptz,
    ADD COLUMN IF NOT EXISTS decision_by text,
    ADD COLUMN IF NOT EXISTS print_payload jsonb;

ALTER TABLE public.customer_table_sessions
    ADD COLUMN IF NOT EXISTS booking_started_at text,
    ADD COLUMN IF NOT EXISTS order_no integer;

ALTER TABLE public.customer_table_sessions
    ADD COLUMN IF NOT EXISTS decision_mode text NOT NULL DEFAULT 'web',
    ADD COLUMN IF NOT EXISTS code_scheme text NOT NULL DEFAULT 'legacy';

ALTER TABLE public.customer_table_orders
    ADD COLUMN IF NOT EXISTS cart_items jsonb;

CREATE TABLE IF NOT EXISTS public."CustomerQrSessions" (
    id text PRIMARY KEY,
    data jsonb NOT NULL,
    updated_at timestamptz DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS public."CustomerQrDecisions" (
    id text PRIMARY KEY,
    data jsonb NOT NULL,
    updated_at timestamptz DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS public."CustomerQrOrders" (
    id text PRIMARY KEY,
    data jsonb NOT NULL,
    updated_at timestamptz DEFAULT clock_timestamp()
);

CREATE TABLE IF NOT EXISTS public.local_customer_qr_sessions (
    table_id text PRIMARY KEY,
    session_id uuid NOT NULL UNIQUE,
    table_version timestamptz NOT NULL,
    created_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    booking_started_at text,
    order_no integer
);

ALTER TABLE public.local_customer_qr_sessions
    ADD COLUMN IF NOT EXISTS display_code text;

CREATE TABLE IF NOT EXISTS public.local_customer_qr_decisions (
    request_id uuid PRIMARY KEY,
    status text NOT NULL CHECK (status IN ('accepted', 'rejected'))
);

CREATE OR REPLACE FUNCTION public.receive_local_customer_qr_session()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    v_table_time timestamptz;
    v_created_at timestamptz;
BEGIN
    v_created_at := (NEW.data->>'createdAt')::timestamptz;
    IF v_created_at <= clock_timestamp() - interval '4 hours'
        OR v_created_at > clock_timestamp() + interval '5 minutes'
        OR COALESCE(NEW.data->>'codeDigest', '') !~ '^[0-9a-f]{64}$' THEN
        RETURN NEW;
    END IF;
    SELECT updated_at INTO v_table_time FROM public."HallsTables"
    WHERE id = NEW.data->>'tableId' AND data->>'posManagerId' = NEW.data->>'m_id'
      AND data->>'posId' = NEW.data->>'p_id' AND data->>'available' = 'true'
    FOR SHARE;
    IF NOT FOUND THEN
        RETURN NEW;
    END IF;

    INSERT INTO public.customer_table_sessions
        (table_id, session_id, manager_id, branch_id, code_digest,
         created_at, table_version, decision_mode, code_scheme)
    VALUES (NEW.data->>'tableId', NEW.id::uuid, NEW.data->>'m_id', NEW.data->>'p_id',
            NEW.data->>'codeDigest', v_created_at, v_table_time, 'local',
            COALESCE(NEW.data->>'codeScheme', 'legacy'))
    ON CONFLICT (table_id) DO UPDATE SET
        session_id = EXCLUDED.session_id, manager_id = EXCLUDED.manager_id,
        branch_id = EXCLUDED.branch_id, code_digest = EXCLUDED.code_digest,
        created_at = EXCLUDED.created_at, table_version = EXCLUDED.table_version,
        decision_mode = 'local', code_scheme = EXCLUDED.code_scheme, failed_attempts = 0, booking_started_at = NULL, order_no = NULL
    WHERE customer_table_sessions.created_at < EXCLUDED.created_at;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.receive_local_customer_qr_decision()
RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.data->>'status' NOT IN ('accepted', 'rejected') THEN
        RETURN NEW;
    END IF;
    IF NEW.data->>'status' = 'accepted' AND NOT EXISTS (
        SELECT 1 FROM public."HallsTables"
        WHERE id = NEW.data->>'tableId' AND data->>'posManagerId' = NEW.data->>'m_id'
          AND data->>'posId' = NEW.data->>'p_id' AND data->>'available' = 'false'
          AND data->>'bookFrom' = NEW.data->>'bookingStartedAt'
    ) THEN
        RETURN NEW;
    END IF;
    UPDATE public.customer_table_sessions
    SET booking_started_at = NEW.data->>'bookingStartedAt',
        order_no = (NEW.data->>'orderNo')::integer
    WHERE NEW.data->>'status' = 'accepted' AND decision_mode = 'local'
      AND session_id = (NEW.data->>'sessionId')::uuid
      AND table_id = NEW.data->>'tableId' AND manager_id = NEW.data->>'m_id'
      AND branch_id = NEW.data->>'p_id';
    UPDATE public.customer_table_orders
    SET status = NEW.data->>'status', decision_at = clock_timestamp(),
        decision_by = NEW.data->>'employeeId'
    WHERE status = 'pending' AND request_id = NEW.id::uuid
      AND session_id = (NEW.data->>'sessionId')::uuid
      AND table_id = NEW.data->>'tableId' AND manager_id = NEW.data->>'m_id'
      AND branch_id = NEW.data->>'p_id'
      AND EXISTS (
          SELECT 1 FROM public.customer_table_sessions
          WHERE session_id = customer_table_orders.session_id AND decision_mode = 'local'
      );
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS receive_local_customer_qr_session ON public."CustomerQrSessions";
CREATE TRIGGER receive_local_customer_qr_session
AFTER INSERT OR UPDATE ON public."CustomerQrSessions"
FOR EACH ROW EXECUTE FUNCTION public.receive_local_customer_qr_session();

DROP TRIGGER IF EXISTS receive_local_customer_qr_decision ON public."CustomerQrDecisions";
CREATE TRIGGER receive_local_customer_qr_decision
AFTER INSERT OR UPDATE ON public."CustomerQrDecisions"
FOR EACH ROW EXECUTE FUNCTION public.receive_local_customer_qr_decision();

-- Magic ERP: add exactly one counter snapshot per business operation.
-- Preserve the installed invoice, stock and hall logic. Fail closed on unknown bodies.
DO $migration$
DECLARE
    undo CONSTANT boolean := false;
    fn regprocedure;
    ddl text;
    src text;
    hall boolean;
    anchor text;
    original text[];
    patched text[];
    a text;
    b text;
    i int;
BEGIN
    PERFORM pg_advisory_xact_lock(hashtextextended('magic.pos.counter.queue.v1',0));
    IF to_regprocedure('public.warehouse_next_queue_id(bigint)') IS NULL THEN
        RAISE EXCEPTION 'Missing shared queue allocator';
    END IF;
    IF NOT undo AND EXISTS (
        SELECT FROM pg_trigger WHERE tgrelid='public."POS_settings"'::regclass
        AND NOT tgisinternal AND tgenabled <> 'D' AND (tgtype::int & 20) <> 0
    ) THEN
        RAISE EXCEPTION 'Review existing POS_settings write triggers before upgrading';
    END IF;
    FOREACH fn IN ARRAY ARRAY[
        'public.create_invoice(jsonb,jsonb,jsonb,boolean,boolean,boolean)'::regprocedure,
        'public.update_invoice(jsonb,jsonb,jsonb,boolean,boolean)'::regprocedure,
        'public.book_table(jsonb,text,jsonb,boolean)'::regprocedure
    ] LOOP
        SELECT pg_get_functiondef(oid), prosrc, proname='book_table'
          INTO STRICT ddl,src,hall FROM pg_proc WHERE oid=fn;
        anchor := CASE WHEN fn='public.update_invoice(jsonb,jsonb,jsonb,boolean,boolean)'::regprocedure
                  THEN 'INSERT INTO "task_queue" (id, actiontype, collection, doc_id, data, old_data, createdat, issynced, m_id, p_id)'
                  ELSE 'v_queue_id := public.warehouse_next_queue_id(' END;
        original := ARRAY[
          'v_pos_settings_data JSONB;',
          'SELECT data INTO v_pos_settings_data',
          CASE WHEN hall THEN '            WHERE id = v_pos_id FOR UPDATE;' ELSE '        WHERE id = v_pos_id;' END,
          'INSERT INTO "POS_settings" (id, data) VALUES (v_pos_id, v_pos_settings_data);',
          anchor
        ];
        patched := ARRAY[
          original[1] || E'\n    v_magic_settings_before JSONB; -- magic_counter_queue_v1',
          'SELECT data, data INTO v_pos_settings_data, v_magic_settings_before',
          CASE WHEN hall THEN '            ' ELSE '        ' END || 'WHERE id = v_pos_id FOR UPDATE; -- magic_counter_lock_v1',
          $init$INSERT INTO "POS_settings" (id, data) VALUES (v_pos_id, v_pos_settings_data)
                ON CONFLICT (id) DO NOTHING;
            IF NOT FOUND THEN
                SELECT data, data INTO STRICT v_pos_settings_data, v_magic_settings_before
                FROM public."POS_settings" WHERE id=v_pos_id FOR UPDATE;
            END IF;$init$,
          $emit$IF v_pos_settings_data IS NOT NULL
               AND v_pos_settings_data IS DISTINCT FROM v_magic_settings_before
               AND current_setting('magic_pos.from_sync', true) IS DISTINCT FROM 'true' THEN
                IF NULLIF(v_pos_id,'') IS NULL OR NULLIF(v_pos_manager_id,'') IS NULL
                   OR COALESCE(NULLIF(v_pos_settings_data->>'m_id',''), v_pos_manager_id) <> v_pos_manager_id
                   OR COALESCE(NULLIF(v_pos_settings_data->>'posManagerId',''), v_pos_manager_id) <> v_pos_manager_id
                   OR COALESCE(NULLIF(v_pos_settings_data->>'p_id',''), v_pos_id) <> v_pos_id
                   OR COALESCE(NULLIF(v_pos_settings_data->>'posId',''), v_pos_id) <> v_pos_id THEN
                    RAISE EXCEPTION 'Invalid POS_settings branch or manager';
                END IF;
                INSERT INTO public.task_queue
                    (id,actiontype,collection,doc_id,data,old_data,createdat,issynced,m_id,p_id,user_id)
                VALUES (public.warehouse_next_queue_id((extract(epoch FROM clock_timestamp())*1000)::bigint),
                    CASE WHEN v_magic_settings_before IS NULL THEN 'set' ELSE 'update' END,
                    'POS_settings',v_pos_id,v_pos_settings_data,v_magic_settings_before,
                    clock_timestamp(),false,v_pos_manager_id,v_pos_id,v_user_id);
            END IF;
            $emit$ || anchor
        ];
        patched := ARRAY(SELECT replace(u, E'\r\n', E'\n') FROM unnest(patched) AS u);
        IF strpos(src,'magic_counter_queue_v1')=0 AND strpos(src,'''POS_settings''')>0 THEN
            RAISE EXCEPTION 'Review existing POS_settings queue code in %',fn;
        END IF;
        IF strpos(src,'UPDATE "POS_settings" SET data = v_pos_settings_data')=0
           OR (NOT hall AND strpos(lower(src),'if not p_from_sync then')=0) THEN
            RAISE EXCEPTION 'Unexpected settings or sync guard in %',fn;
        END IF;
        FOR i IN 1..5 LOOP
            a := CASE WHEN undo THEN patched[i] ELSE original[i] END;
            b := CASE WHEN undo THEN original[i] ELSE patched[i] END;
            IF (strpos(src,'magic_counter_queue_v1')>0) <> undo THEN
                IF strpos(src,b)=0 THEN RAISE EXCEPTION 'Partial patch in %, step %',fn,i; END IF;
                CONTINUE;
            END IF;
            IF array_length(string_to_array(ddl,a),1) IS DISTINCT FROM 2 THEN
                RAISE EXCEPTION 'Unexpected definition for %, step %',fn,i;
            END IF;
            ddl := replace(ddl,a,b);
        END LOOP;
        IF (strpos(src,'magic_counter_queue_v1')>0) = undo THEN EXECUTE ddl; END IF;
    END LOOP;
END
$migration$;


COMMIT;

BEGIN;
CREATE OR REPLACE FUNCTION public.magic_repair_branch_settings(branch_id text, manager text)
RETURNS void LANGUAGE plpgsql SET search_path=pg_catalog,public AS $fn$
DECLARE
 cfg jsonb := '{"billOfExchangeCount":1,"invoiceCount":1,"purchaseInvoiceCount":1,"returnPurchaseInvoiceCount":1,"invoicePaymentCount":1,"receiptVoucherCount":1,"entryVoucherCount":1,"releaseVoucherCount":1,"defectiveVoucherCount":1,"changeVoucherCount":1,"hallBookCount":1,"orderNo":1,"reportNo":1,"autoBarcode":1000000001,"transactionPassword":"","countDefault":false,"isSync":false,"autoSyncWithFawtara":false,"printFawtaraQR":false,"defaultTax":0,"clientId":"","secretKey":"","supplierName":"","supplierTaxNo":""}'::jsonb;
 snapshot jsonb; r record; n numeric; k text;
BEGIN
 IF nullif(manager,'') IS NULL OR nullif(branch_id,'') IS NULL OR EXISTS
 (SELECT FROM public."POS_settings" WHERE id=branch_id) THEN RETURN; END IF;
 SELECT coalesce(nullif(data,'null'::jsonb),old_data) INTO snapshot
 FROM public.task_queue WHERE collection='POS_settings' AND doc_id=branch_id
 AND m_id=manager AND p_id=branch_id
 AND jsonb_typeof(coalesce(nullif(data,'null'::jsonb),old_data))='object'
 ORDER BY id DESC LIMIT 1;
 cfg:=cfg||coalesce(snapshot,'{}'::jsonb);
 FOR r IN SELECT * FROM (VALUES
 ('StockVouchers','billNo','voucherType','1',ARRAY['entryVoucherCount']),
 ('StockVouchers','billNo','voucherType','2',ARRAY['releaseVoucherCount']),
 ('StockVouchers','billNo','voucherType','3',ARRAY['defectiveVoucherCount']),
 ('StockVouchers','billNo','voucherType','4',ARRAY['changeVoucherCount']),
 ('CashInvoices','billNo','','',ARRAY['invoiceCount']),
 ('CashInvoices','orderNo','','',ARRAY['orderNo']),
 ('PurchaseInvoices','billNo','paymentType','0',ARRAY['purchaseInvoiceCount']),
 ('PurchaseInvoices','billNo','paymentType','1',ARRAY['returnPurchaseInvoiceCount']),
 ('Payments','billNo','','',ARRAY['invoicePaymentCount','receiptVoucherCount','billOfExchangeCount']),
 ('TableLog','orderNo','','',ARRAY['orderNo']),
 ('TableLog','hallBookCount','','',ARRAY['hallBookCount']),
 ('Sessions','reportNo','','',ARRAY['reportNo']),
 ('Categories','serialNo','','',ARRAY['autoBarcode'])
 ) v(tbl,field,kind,wanted,keys) LOOP
 IF to_regclass(format('public.%I',r.tbl)) IS NULL THEN CONTINUE; END IF;
 EXECUTE format('SELECT max((data->>$3)::numeric)+1 FROM public.%I
 WHERE coalesce(nullif(data->>''posId'',''''),data->>''p_id'')=$1
 AND coalesce(nullif(data->>''posManagerId'',''''),nullif(data->>''m_id'',''''),$2)=$2
 AND (data->>$3) ~ ''^[0-9]{1,18}$'' AND ($4='''' OR data->>$4=$5)',r.tbl)
 INTO n USING branch_id,manager,r.field,r.kind,r.wanted;
 IF n IS NOT NULL THEN FOREACH k IN ARRAY r.keys LOOP
 cfg:=jsonb_set(cfg,ARRAY[k],to_jsonb(greatest(n,(cfg->>k)::numeric)));
 END LOOP; END IF;
 END LOOP;
 INSERT INTO public."POS_settings"(id,data) VALUES
 (branch_id,cfg||jsonb_build_object('id',branch_id,'p_id',branch_id,'posId',branch_id,
 'm_id',manager,'posManagerId',manager))
 ON CONFLICT(id) DO NOTHING;
END $fn$;
REVOKE ALL ON FUNCTION public.magic_repair_branch_settings(text,text) FROM PUBLIC;
CREATE OR REPLACE FUNCTION public.magic_init_branch_settings() RETURNS trigger
LANGUAGE plpgsql AS $trigger$
BEGIN
 PERFORM public.magic_repair_branch_settings(NEW.id,coalesce(nullif(NEW.data->>'posAdminManagerId',''),NEW.data->>'m_id'));
 RETURN NEW;
END $trigger$;
DROP TRIGGER IF EXISTS magic_init_branch_settings ON public."PointOfSales";
CREATE CONSTRAINT TRIGGER magic_init_branch_settings AFTER INSERT OR UPDATE ON public."PointOfSales"
 DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION public.magic_init_branch_settings();
SELECT public.magic_repair_branch_settings(p.id,coalesce(nullif(p.data->>'posAdminManagerId',''),p.data->>'m_id'))
FROM public."PointOfSales" p WHERE NOT EXISTS (SELECT FROM public."POS_settings" s WHERE s.id=p.id);
COMMIT;

-- sync_unblock_update.sql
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

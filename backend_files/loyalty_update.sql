-- loyalty_update.sql
-- Customer loyalty points. Off for every branch until its owner turns it on.
-- Safe to re-run. Run on the cloud database and on each branch database, after
-- warehouse_update.sql and sync_unblock_update.sql.
--
-- There is no stored balance. Every sale carries its own points in data->'loyalty'
-- and the balance is added up from the invoices, so late sync, cancelling and
-- returns can never leave a wrong total behind:
--   rate        points per dinar when the sale was paid
--   earned      points this sale gives to data->>'customerId'
--   redeemed    points spent on this sale by redeemedBy
--   discount    dinars taken off the sale for those points
--   returned    points taken back by a return that names no original invoice
BEGIN;

CREATE OR REPLACE FUNCTION public.loyalty_settings(p_branch text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'enabled', COALESCE(s.data->>'loyaltyEnabled', '') = 'true',
        'pointsPerDinar', GREATEST(COALESCE(public.warehouse_decimal(s.data->>'loyaltyPointsPerDinar'), 10), 0),
        'pointsForDinar', CASE WHEN public.warehouse_decimal(s.data->>'loyaltyPointsForDinar') > 0
                               THEN public.warehouse_decimal(s.data->>'loyaltyPointsForDinar') ELSE 1000 END,
        'minRedeem', GREATEST(COALESCE(public.warehouse_decimal(s.data->>'loyaltyMinRedeem'), 1000), 0),
        'maxPercent', LEAST(GREATEST(COALESCE(public.warehouse_decimal(s.data->>'loyaltyMaxPercent'), 100), 0), 100),
        'expiryDays', GREATEST(COALESCE(public.warehouse_decimal(s.data->>'loyaltyExpiryDays'), 0), 0),
        'onCredit', COALESCE(s.data->>'loyaltyOnCredit', '') = 'true'
    )
    FROM (SELECT 1) one LEFT JOIN public."POS_settings" s ON s.id = p_branch;
$$;

CREATE OR REPLACE FUNCTION public.loyalty_goods(p_invoice jsonb)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(sum(COALESCE(public.warehouse_decimal(line->>'totalPrice'), 0)), 0)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_invoice->'cartItems') = 'array'
                                   THEN p_invoice->'cartItems' ELSE '[]'::jsonb END) line;
$$;

-- The whole-invoice discount in dinars.
CREATE OR REPLACE FUNCTION public.loyalty_discount(p_invoice jsonb)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN p_invoice->>'isDisPercent' = 'true'
                THEN round(round(public.loyalty_goods(p_invoice), 3) * amount / 100, 3)
                ELSE amount END
    FROM (SELECT COALESCE(public.warehouse_decimal(p_invoice->>'discountAmount'), 0) AS amount) d;
$$;

-- Goods after discounts. Service and delivery fees earn no points.
CREATE OR REPLACE FUNCTION public.loyalty_net(p_invoice jsonb)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(round(public.loyalty_goods(p_invoice) - public.loyalty_discount(p_invoice), 3), 0);
$$;

CREATE OR REPLACE FUNCTION public.loyalty_value(p_points numeric, p_points_for_dinar numeric)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT floor(p_points * 1000 / p_points_for_dinar) / 1000;
$$;

CREATE OR REPLACE FUNCTION public.loyalty_stamp()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    settings jsonb;
    before jsonb;
    stamp jsonb := '{}';
    requested numeric := NULLIF(current_setting('magic_pos.loyalty_redeem', true), '')::numeric;
    kind text := NEW.data->>'type';
    was text;
    rate numeric;
    redeemed numeric;
    discount numeric;
    holder text;
    available numeric;
BEGIN
    -- A synced invoice keeps the points of the database that made the sale.
    IF current_setting('magic_pos.warehouse_import', true) = 'on' THEN
        RETURN NEW;
    END IF;
    IF TG_OP = 'UPDATE' THEN
        before := OLD.data->'loyalty';
        was := OLD.data->>'type';
    END IF;
    NEW.data := NEW.data - 'loyalty' - 'loyaltyRedeem' - 'loyaltyDiscount';
    -- The other parts of a split payment repeat the same goods.
    IF NEW.data->>'warehouseTenderCopy' = 'true' THEN
        RETURN NEW;
    END IF;
    settings := public.loyalty_settings(NEW.data->>'posId');
    IF before IS NULL AND settings->>'enabled' <> 'true' THEN
        RETURN NEW;
    END IF;

    IF kind = '11' THEN
        IF before IS NOT NULL THEN
            stamp := before;
        ELSIF TG_OP = 'INSERT' AND COALESCE(NEW.data->>'customerId', '') <> ''
              AND COALESCE(NEW.data->'cartItems'->0->>'originalInvoiceId', '') = '' THEN
            stamp := jsonb_build_object('returned',
                floor(public.loyalty_net(NEW.data) * (settings->>'pointsPerDinar')::numeric));
        END IF;
    ELSE
        rate := (before->>'rate')::numeric;
        IF kind IN ('1', '8', '9') OR (kind = '4' AND settings->>'onCredit' = 'true') THEN
            -- An old sale that never had points gets none from being edited later.
            IF rate IS NULL AND settings->>'enabled' = 'true'
               AND (was IS NULL OR was NOT IN ('1', '3', '8', '9', '11')) THEN
                rate := (settings->>'pointsPerDinar')::numeric;
            END IF;
            IF rate IS NOT NULL THEN
                stamp := jsonb_build_object('earned', floor(public.loyalty_net(NEW.data) * rate));
            END IF;
        END IF;
        IF rate IS NOT NULL THEN
            stamp := stamp || jsonb_build_object('rate', rate);
        END IF;

        redeemed := COALESCE((before->>'redeemed')::numeric, 0);
        discount := COALESCE((before->>'discount')::numeric, 0);
        holder := before->>'redeemedBy';
        IF requested IS NOT NULL AND (requested <> redeemed
              OR (requested > 0 AND holder IS DISTINCT FROM NEW.data->>'customerId')) THEN
            redeemed := requested;
            discount := public.loyalty_value(requested, (settings->>'pointsForDinar')::numeric);
            holder := NEW.data->>'customerId';
        END IF;
        -- When the discount is edited down, the points it no longer uses go back.
        available := public.loyalty_discount(NEW.data);
        IF redeemed > 0 AND kind <> '3' AND available < discount - 0.001 THEN
            redeemed := CASE WHEN available > 0 THEN ceil(redeemed * available / discount) ELSE 0 END;
            discount := GREATEST(available, 0);
        END IF;
        IF redeemed > 0 THEN
            stamp := stamp || jsonb_build_object(
                'redeemed', redeemed, 'discount', discount, 'redeemedBy', holder);
        END IF;
    END IF;
    IF stamp <> '{}' THEN
        NEW.data := NEW.data || jsonb_build_object('loyalty', stamp);
    END IF;
    RETURN NEW;
END;
$$;

-- Named to run after warehouse_sale_snapshot_trigger, which marks split payments.
DROP TRIGGER IF EXISTS zz_loyalty_stamp ON public."CashInvoices";
CREATE TRIGGER zz_loyalty_stamp BEFORE INSERT OR UPDATE OF data ON public."CashInvoices"
FOR EACH ROW EXECUTE FUNCTION public.loyalty_stamp();

-- The queued copy of an invoice carries the points that were saved with it.
CREATE OR REPLACE FUNCTION public.loyalty_queue()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    stored jsonb;
BEGIN
    IF NEW.collection = 'CashInvoices' AND NEW.actiontype IN ('set', 'update')
       AND jsonb_typeof(NEW.data) = 'object' THEN
        SELECT data->'loyalty' INTO stored FROM public."CashInvoices" WHERE id = NEW.doc_id;
        IF FOUND THEN
            NEW.data := NEW.data - 'loyalty' - 'loyaltyRedeem' - 'loyaltyDiscount';
            IF stored IS NOT NULL THEN
                NEW.data := NEW.data || jsonb_build_object('loyalty', stored);
            END IF;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS zz_loyalty_queue ON public.task_queue;
CREATE TRIGGER zz_loyalty_queue BEFORE INSERT ON public.task_queue
FOR EACH ROW EXECUTE FUNCTION public.loyalty_queue();

CREATE INDEX IF NOT EXISTS idx_cash_invoices_loyalty_customer
    ON public."CashInvoices" ((data->>'customerId')) WHERE data ? 'loyalty';
CREATE INDEX IF NOT EXISTS idx_cash_invoices_loyalty_holder
    ON public."CashInvoices" ((data->'loyalty'->>'redeemedBy')) WHERE data ? 'loyalty';
CREATE INDEX IF NOT EXISTS idx_cash_invoices_return_original
    ON public."CashInvoices" ((data->'cartItems'->0->>'originalInvoiceId'))
    WHERE data->>'type' = '11';

-- How much of a sale came back through returns that name it, from 0 to 1.
CREATE OR REPLACE FUNCTION public.loyalty_returned_share(p_id text, p_invoice jsonb)
RETURNS numeric LANGUAGE sql STABLE AS $$
    WITH back AS (
        SELECT line->>'originalLineId' AS key,
               sum(COALESCE(public.warehouse_decimal(line->>'quantity'), 0)) AS quantity
        FROM public."CashInvoices" r
        CROSS JOIN LATERAL jsonb_array_elements(r.data->'cartItems') line
        WHERE r.data->>'type' = '11' AND r.data->'cartItems'->0->>'originalInvoiceId' = p_id
        GROUP BY 1
    ), sold AS (
        SELECT CASE WHEN COALESCE(line->>'id', '') <> '' AND count(*) OVER (PARTITION BY line->>'id') = 1
                    THEN line->>'id' ELSE '#' || (position - 1) END AS key,
               COALESCE(public.warehouse_decimal(line->>'quantity'), 0) AS quantity,
               COALESCE(public.warehouse_decimal(line->>'totalPrice'), 0) AS total
        FROM jsonb_array_elements(p_invoice->'cartItems') WITH ORDINALITY AS lines(line, position)
        WHERE EXISTS (SELECT 1 FROM back)
    )
    SELECT LEAST(COALESCE(sum(sold.total * LEAST(back.quantity / NULLIF(sold.quantity, 0), 1))
                          / NULLIF((SELECT sum(total) FROM sold), 0), 0), 1)
    FROM sold JOIN back USING (key);
$$;

-- Every change to a customer's points, oldest first, with the balance after it.
CREATE OR REPLACE FUNCTION public.loyalty_history(p_branch text, p_customer text)
RETURNS TABLE (invoice_id text, bill_no text, at bigint, kind text,
               earned numeric, redeemed numeric, balance numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    sale record;
    share numeric;
    lifetime numeric := (public.loyalty_settings(p_branch)->>'expiryDays')::numeric * 86400000;
    now_ms bigint := (extract(epoch FROM now()) * 1000)::bigint;
    last_sale bigint;
    total numeric := 0;
BEGIN
    IF COALESCE(p_customer, '') = '' THEN
        RETURN;
    END IF;
    FOR sale IN
        SELECT i.id, i.data,
               COALESCE(public.warehouse_decimal(i.data->>'date'), 0)::bigint AS sold_at
        FROM public."CashInvoices" i
        WHERE i.data ? 'loyalty' AND i.data->>'posId' = p_branch
          AND i.data->>'type' NOT IN ('2', '3')
          AND (i.data->>'customerId' = p_customer OR i.data->'loyalty'->>'redeemedBy' = p_customer)
        ORDER BY sold_at, i.id
    LOOP
        IF sale.data->>'type' = '11' THEN
            earned := -COALESCE((sale.data->'loyalty'->>'returned')::numeric, 0);
            CONTINUE WHEN earned = 0;
            redeemed := 0;
            kind := 'return';
            -- The goods may be older than the program: never push into minus.
            earned := GREATEST(earned, -GREATEST(total, 0));
        ELSE
            share := public.loyalty_returned_share(sale.id, sale.data);
            earned := CASE WHEN sale.data->>'customerId' = p_customer
                THEN COALESCE((sale.data->'loyalty'->>'earned')::numeric, 0) ELSE 0 END;
            redeemed := CASE WHEN sale.data->'loyalty'->>'redeemedBy' = p_customer
                THEN COALESCE((sale.data->'loyalty'->>'redeemed')::numeric, 0) ELSE 0 END;
            CONTINUE WHEN earned = 0 AND redeemed = 0;
            earned := earned - round(earned * share);
            redeemed := redeemed - round(redeemed * share);
            kind := CASE WHEN share > 0 THEN 'returned_sale' ELSE 'sale' END;
            IF lifetime > 0 AND total > 0 AND last_sale IS NOT NULL
               AND sale.sold_at - last_sale > lifetime THEN
                RETURN QUERY SELECT ''::text, ''::text, (last_sale + lifetime)::bigint, 'expired'::text,
                                    -total, 0::numeric, 0::numeric;
                total := 0;
            END IF;
            last_sale := sale.sold_at;
        END IF;
        total := total + earned - redeemed;
        invoice_id := sale.id;
        bill_no := COALESCE(sale.data->>'billNo', '');
        at := sale.sold_at;
        balance := total;
        RETURN NEXT;
    END LOOP;
    IF lifetime > 0 AND total > 0 AND last_sale IS NOT NULL AND now_ms - last_sale > lifetime THEN
        RETURN QUERY SELECT ''::text, ''::text, (last_sale + lifetime)::bigint, 'expired'::text,
                            -total, 0::numeric, 0::numeric;
    END IF;
END;
$$;

CREATE OR REPLACE FUNCTION public.loyalty_balance(p_branch text, p_customer text)
RETURNS numeric LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT h.balance FROM public.loyalty_history(p_branch, p_customer)
                     WITH ORDINALITY AS h(invoice_id, bill_no, at, kind, earned, redeemed, balance, position)
                     ORDER BY h.position DESC LIMIT 1), 0);
$$;

-- Checks points a cashier wants to spend on an invoice about to be saved, and holds
-- the customer until the transaction ends. Returns a refusal, or null when accepted.
CREATE OR REPLACE FUNCTION public.loyalty_refusal(p_branch text, p_invoice jsonb, p_points numeric)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    settings jsonb;
    customer text := COALESCE(p_invoice->>'customerId', '');
    saved jsonb;
    kept numeric := 0;
    available numeric;
    worth numeric;
    others numeric;
BEGIN
    IF p_points IS NULL OR p_points = 0 OR p_invoice->>'type' IN ('2', '3', '11') THEN
        RETURN NULL;
    END IF;
    IF p_points < 0 OR p_points <> trunc(p_points) THEN
        RETURN 'عدد النقاط غير صالح.';
    END IF;
    IF customer = '' THEN
        RETURN 'اختر العميل قبل استخدام النقاط.';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtextextended('loyalty:' || p_branch || ':' || customer, 0));
    SELECT data INTO saved FROM public."CashInvoices" WHERE id = NULLIF(p_invoice->>'id', '');
    IF saved->'loyalty'->>'redeemedBy' = customer AND saved->>'type' NOT IN ('2', '3', '11') THEN
        kept := COALESCE((saved->'loyalty'->>'redeemed')::numeric, 0);
        -- Points this invoice already holds were checked when it was first saved.
        IF kept = p_points THEN
            RETURN NULL;
        END IF;
    END IF;
    settings := public.loyalty_settings(p_branch);
    IF settings->>'enabled' <> 'true' THEN
        RETURN 'نقاط الولاء غير مفعّلة في هذا الفرع.';
    END IF;
    available := public.loyalty_balance(p_branch, customer) + kept;
    IF p_points > available THEN
        RETURN 'رصيد العميل ' || GREATEST(available, 0) || ' نقطة فقط.';
    END IF;
    IF p_points < (settings->>'minRedeem')::numeric THEN
        RETURN 'أقل عدد نقاط يمكن استخدامه هو ' || (settings->>'minRedeem') || '.';
    END IF;
    worth := public.loyalty_value(p_points, (settings->>'pointsForDinar')::numeric);
    others := public.loyalty_discount(p_invoice) - worth;
    IF worth <= 0 OR others < -0.0015 THEN
        RETURN 'قيمة النقاط لا تطابق خصم الفاتورة. أعد اختيار النقاط.';
    END IF;
    IF worth > (public.loyalty_goods(p_invoice) - GREATEST(others, 0))
               * (settings->>'maxPercent')::numeric / 100 + 0.0015 THEN
        RETURN 'النقاط تتجاوز الحد المسموح من قيمة الفاتورة.';
    END IF;
    RETURN NULL;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.loyalty_refusal(text, jsonb, numeric) FROM PUBLIC;
COMMIT;

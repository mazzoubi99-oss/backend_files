-- loyalty_update.sql
-- Customer loyalty points. Off for every store until its owner turns it on.
-- Safe to re-run. Run on the cloud database and on each branch database, after
-- warehouse_update.sql and sync_unblock_update.sql.
--
-- There is no stored balance. Every sale carries its own points in data->'loyalty'
-- and the balance is added up from the invoices, so late sync, cancelling and
-- returns can never leave a wrong total behind:
--   rate        points per dinar when the sale was paid
--   rules       item and group rules that applied to its lines
--   earned      points this sale gives to data->>'customerId'
--   redeemed    points spent on this sale by redeemedBy
--   discount    dinars taken off the sale for those points
--   rewards     free items among them
--   returned    points taken back by a return that names no original invoice
--
-- A customer is one member in every branch of the same store (posManagerId), found
-- by phone number. A branch database holds only its own invoices, so it keeps the
-- cloud's answer about the other branches in loyalty_shared.
BEGIN;

DROP FUNCTION IF EXISTS public.loyalty_settings(text);
DROP FUNCTION IF EXISTS public.loyalty_history(text, text);
DROP FUNCTION IF EXISTS public.loyalty_balance(text, text);
DROP FUNCTION IF EXISTS public.loyalty_returned_share(text, jsonb);
DROP FUNCTION IF EXISTS public.loyalty_refusal(text, jsonb, numeric);

CREATE TABLE IF NOT EXISTS public."Customers" (
    id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);

-- Points added or taken by an admin. Written on the cloud only, never changed.
CREATE TABLE IF NOT EXISTS public."LoyaltyAdjustments" (
    id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);

-- What the cloud last said about a member. The empty member holds the store's rules.
CREATE TABLE IF NOT EXISTS public.loyalty_shared (
    m_id text NOT NULL, member text NOT NULL, data jsonb NOT NULL,
    fetched_at timestamptz NOT NULL DEFAULT now(), PRIMARY KEY (m_id, member));

-- One spelling for every way of writing a phone number, or null when it is not one.
CREATE OR REPLACE FUNCTION public.loyalty_phone(p_phone text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN length(phone) < 7 OR phone ~ '^(.)\1*$' THEN NULL ELSE phone END
    FROM (SELECT ltrim(CASE WHEN digits ~ '^962[0-9]{8,}$' THEN substr(digits, 4) ELSE digits END, '0') AS phone
          FROM (SELECT ltrim(regexp_replace(translate(split_part(regexp_replace(
                    COALESCE(p_phone, ''), '[/\\,;|،؛]', '/', 'g'), '/', 1),
                    '٠١٢٣٤٥٦٧٨٩۰۱۲۳۴۵۶۷۸۹', '01234567890123456789'), '[^0-9]', '', 'g'), '0') AS digits) d) p;
$$;

CREATE INDEX IF NOT EXISTS idx_customers_loyalty_phone
    ON public."Customers" ((data->>'posManagerId'), (public.loyalty_phone(data->>'phone')));

-- The same phone is the same member. Without a phone a customer stands alone.
CREATE OR REPLACE FUNCTION public.loyalty_member(p_customer text)
RETURNS text LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT public.loyalty_phone(data->>'phone') FROM public."Customers" WHERE id = p_customer),
                    '#' || p_customer);
$$;

-- The rules of a store: the newest that any of its branches saved.
CREATE OR REPLACE FUNCTION public.loyalty_rules(p_manager text, p_branch text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT data FROM (
        SELECT (SELECT jsonb_object_agg(key, value) FROM jsonb_each(s.data) WHERE key LIKE 'loyalty%') AS data,
               s.id = p_branch AS own
        FROM public."POS_settings" s
        WHERE s.data ? 'loyaltyEnabled'
          AND (s.id = p_branch OR (p_manager <> '' AND s.data->>'posManagerId' = p_manager))
        UNION ALL
        SELECT c.data, false FROM public.loyalty_shared c
        WHERE p_manager <> '' AND c.m_id = p_manager AND c.member = ''
    ) candidates
    ORDER BY COALESCE(public.warehouse_decimal(data->>'loyaltyUpdatedAt'), 0) DESC, own DESC LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION public.loyalty_settings(p_manager text, p_branch text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'enabled', COALESCE(d->>'loyaltyEnabled', '') = 'true',
        'pointsPerDinar', GREATEST(COALESCE(public.warehouse_decimal(d->>'loyaltyPointsPerDinar'), 10), 0),
        'pointsForDinar', CASE WHEN public.warehouse_decimal(d->>'loyaltyPointsForDinar') > 0
                               THEN public.warehouse_decimal(d->>'loyaltyPointsForDinar') ELSE 1000 END,
        'minRedeem', GREATEST(COALESCE(public.warehouse_decimal(d->>'loyaltyMinRedeem'), 1000), 0),
        'maxPercent', LEAST(GREATEST(COALESCE(public.warehouse_decimal(d->>'loyaltyMaxPercent'), 100), 0), 100),
        'expiryDays', GREATEST(COALESCE(public.warehouse_decimal(d->>'loyaltyExpiryDays'), 0), 0),
        'onCredit', COALESCE(d->>'loyaltyOnCredit', '') = 'true',
        'discount', COALESCE(d->>'loyaltyDiscountOn', 'true') = 'true',
        'updatedAt', COALESCE(public.warehouse_decimal(d->>'loyaltyUpdatedAt'), 0),
        'rules', CASE WHEN jsonb_typeof(d->'loyaltyRules') = 'array' THEN d->'loyaltyRules' ELSE '[]' END,
        'rewards', CASE WHEN jsonb_typeof(d->'loyaltyGifts') = 'array' THEN d->'loyaltyGifts' ELSE '[]' END
    )
    FROM (SELECT public.loyalty_rules(COALESCE(p_manager, ''), p_branch) AS d) one;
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

-- Whether a rule or a gift names the item of an invoice line. Every branch has its
-- own item ids, so the same name counts as the same item.
CREATE OR REPLACE FUNCTION public.loyalty_names(p_rule jsonb, p_line jsonb)
RETURNS boolean LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE WHEN COALESCE(p_rule->>'kind', 'item') = 'group'
        THEN p_rule->>'id' = p_line->>'mainItemId'
             OR lower(btrim(p_rule->>'name')) = NULLIF(lower(btrim(p_line->>'mainItemArName')), '')
        ELSE p_rule->>'id' = p_line->>'categoryId'
             OR lower(btrim(p_rule->>'name')) = NULLIF(lower(btrim(p_line->>'categoryArName')), '') END;
$$;

-- The rule of a line. A rule for the item comes before one for its group.
CREATE OR REPLACE FUNCTION public.loyalty_rule(p_line jsonb, p_rules jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT rule FROM jsonb_array_elements(COALESCE(p_rules, '[]')) rule
    WHERE public.loyalty_names(rule, p_line)
    ORDER BY COALESCE(rule->>'kind', 'item') = 'group' LIMIT 1;
$$;

-- Points of one line before the discount of the whole invoice.
CREATE OR REPLACE FUNCTION public.loyalty_line(p_line jsonb, p_rate numeric, p_rule jsonb)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_rule->>'mode'
        WHEN 'none' THEN 0
        WHEN 'rate' THEN total * GREATEST(COALESCE(public.warehouse_decimal(p_rule->>'value'), 0), 0)
        WHEN 'unit' THEN quantity * GREATEST(COALESCE(public.warehouse_decimal(p_rule->>'value'), 0), 0)
        ELSE total * p_rate END
    FROM (SELECT COALESCE(public.warehouse_decimal(p_line->>'totalPrice'), 0) AS total,
                 COALESCE(public.warehouse_decimal(p_line->>'quantity'), 0) AS quantity) line;
$$;

-- Points of a whole invoice. Its discounts lower the points of every line alike.
CREATE OR REPLACE FUNCTION public.loyalty_earned(p_invoice jsonb, p_rate numeric, p_rules jsonb)
RETURNS numeric LANGUAGE sql IMMUTABLE AS $$
    SELECT GREATEST(floor(round(COALESCE(sum(public.loyalty_line(line, p_rate, public.loyalty_rule(line, p_rules)))
        * public.loyalty_net(p_invoice) / NULLIF(public.loyalty_goods(p_invoice), 0), 0), 6)), 0)
    FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_invoice->'cartItems') = 'array'
                                   THEN p_invoice->'cartItems' ELSE '[]'::jsonb END) line;
$$;

-- The rules to keep with an invoice. Items it already had keep the rule they were
-- sold under, whatever the owner changed since.
CREATE OR REPLACE FUNCTION public.loyalty_kept_rules(p_invoice jsonb, p_old jsonb, p_rules jsonb)
RETURNS jsonb LANGUAGE sql IMMUTABLE AS $$
    SELECT COALESCE(jsonb_agg(DISTINCT rule), '[]') FROM (
        SELECT public.loyalty_rule(line, CASE
            WHEN p_old->'loyalty' ? 'rate' AND EXISTS (
                SELECT 1 FROM jsonb_array_elements(p_old->'cartItems') sold
                WHERE sold->>'categoryId' = line->>'categoryId')
            THEN p_old->'loyalty'->'rules' ELSE p_rules END) AS rule
        FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_invoice->'cartItems') = 'array'
                                       THEN p_invoice->'cartItems' ELSE '[]'::jsonb END) line
    ) used WHERE rule IS NOT NULL;
$$;

CREATE OR REPLACE FUNCTION public.loyalty_stamp()
RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE
    settings jsonb;
    before jsonb;
    stamp jsonb := '{}';
    -- Set by loyalty_refusal once it accepted the points: redeemed, discount and rewards.
    spend jsonb := NULLIF(current_setting('magic_pos.loyalty_spend', true), '')::jsonb;
    kind text := NEW.data->>'type';
    was text;
    rate numeric;
    redeemed numeric;
    discount numeric;
    holder text;
    rewards jsonb;
    rules jsonb;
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
    NEW.data := NEW.data - 'loyalty' - 'loyaltyRedeem' - 'loyaltyDiscount' - 'loyaltyRewards';
    -- The other parts of a split payment repeat the same goods.
    IF NEW.data->>'warehouseTenderCopy' = 'true' THEN
        RETURN NEW;
    END IF;
    settings := public.loyalty_settings(NEW.data->>'posManagerId', NEW.data->>'posId');
    IF before IS NULL AND settings->>'enabled' <> 'true' THEN
        RETURN NEW;
    END IF;

    IF kind = '11' THEN
        IF before IS NOT NULL THEN
            stamp := before;
        ELSIF TG_OP = 'INSERT' AND COALESCE(NEW.data->>'customerId', '') <> ''
              AND COALESCE(NEW.data->'cartItems'->0->>'originalInvoiceId', '') = '' THEN
            stamp := jsonb_build_object('returned',
                public.loyalty_earned(NEW.data, (settings->>'pointsPerDinar')::numeric, settings->'rules'));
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
                rules := public.loyalty_kept_rules(NEW.data, CASE WHEN TG_OP = 'UPDATE' THEN OLD.data END,
                                                   settings->'rules');
                stamp := jsonb_build_object('earned', public.loyalty_earned(NEW.data, rate, rules));
            END IF;
        END IF;
        IF rate IS NOT NULL THEN
            stamp := stamp || jsonb_build_object('rate', rate);
            rules := COALESCE(rules, before->'rules', '[]');
            IF rules <> '[]' THEN
                stamp := stamp || jsonb_build_object('rules', rules);
            END IF;
        END IF;

        redeemed := COALESCE((before->>'redeemed')::numeric, 0);
        discount := COALESCE((before->>'discount')::numeric, 0);
        holder := before->>'redeemedBy';
        rewards := before->'rewards';
        IF spend IS NOT NULL THEN
            redeemed := (spend->>'redeemed')::numeric;
            discount := (spend->>'discount')::numeric;
            rewards := spend->'rewards';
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
            IF jsonb_array_length(COALESCE(rewards, '[]')) > 0 THEN
                stamp := stamp || jsonb_build_object('rewards', rewards);
            END IF;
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
            NEW.data := NEW.data - 'loyalty' - 'loyaltyRedeem' - 'loyaltyDiscount' - 'loyaltyRewards';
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
CREATE INDEX IF NOT EXISTS idx_cash_invoices_loyalty_store
    ON public."CashInvoices" ((data->>'posManagerId')) WHERE data ? 'loyalty';

-- How much of a sale came back through returns that name it, from 0 to 1: the share
-- of its price, for the points it spent, and of its points, for those it earned.
CREATE OR REPLACE FUNCTION public.loyalty_returned(p_id text, p_invoice jsonb,
                                                   OUT price numeric, OUT points numeric)
LANGUAGE sql STABLE AS $$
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
               COALESCE(public.warehouse_decimal(line->>'totalPrice'), 0) AS total,
               public.loyalty_line(line, COALESCE((p_invoice->'loyalty'->>'rate')::numeric, 0),
                   public.loyalty_rule(line, p_invoice->'loyalty'->'rules')) AS worth
        FROM jsonb_array_elements(p_invoice->'cartItems') WITH ORDINALITY AS lines(line, position)
        WHERE EXISTS (SELECT 1 FROM back)
    )
    SELECT LEAST(COALESCE(sum(total * part) / NULLIF((SELECT sum(total) FROM sold), 0), 0), 1),
           LEAST(COALESCE(sum(worth * part) / NULLIF((SELECT sum(worth) FROM sold), 0), 0), 1)
    FROM (SELECT total, worth, LEAST(back.quantity / NULLIF(sold.quantity, 0), 1) AS part
          FROM sold JOIN back USING (key)) returned;
$$;

-- Everything this database knows about a member's points, in no order.
CREATE OR REPLACE FUNCTION public.loyalty_entries(p_manager text, p_member text)
RETURNS TABLE (branch text, invoice_id text, bill_no text, at bigint, kind text,
               earned numeric, redeemed numeric, note text)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    sale record;
    share record;
    people text[];
BEGIN
    IF COALESCE(p_manager, '') = '' OR COALESCE(p_member, '') IN ('', '#') THEN
        RETURN;
    END IF;
    IF p_member LIKE '#%' THEN
        people := ARRAY[substr(p_member, 2)];
    ELSE
        SELECT COALESCE(array_agg(c.id), '{}') INTO people FROM public."Customers" c
        WHERE c.data->>'posManagerId' = p_manager AND public.loyalty_phone(c.data->>'phone') = p_member;
    END IF;
    FOR sale IN
        SELECT i.id, i.data
        FROM public."CashInvoices" i
        -- Joined to '' so that a few customers are not looked up through the whole store.
        WHERE i.data ? 'loyalty' AND (i.data->>'posManagerId') || '' = p_manager
          AND i.data->>'type' NOT IN ('2', '3')
          AND (i.data->>'customerId' = ANY (people) OR i.data->'loyalty'->>'redeemedBy' = ANY (people))
    LOOP
        branch := COALESCE(sale.data->>'posId', '');
        invoice_id := sale.id;
        bill_no := COALESCE(sale.data->>'billNo', '');
        at := COALESCE(public.warehouse_decimal(sale.data->>'date'), 0)::bigint;
        note := '';
        IF sale.data->>'type' = '11' THEN
            kind := 'return';
            earned := -COALESCE((sale.data->'loyalty'->>'returned')::numeric, 0);
            redeemed := 0;
        ELSE
            SELECT 0::numeric AS price, 0::numeric AS points INTO share;
            IF EXISTS (SELECT 1 FROM public."CashInvoices" r WHERE r.data->>'type' = '11'
                       AND r.data->'cartItems'->0->>'originalInvoiceId' = sale.id) THEN
                SELECT * INTO share FROM public.loyalty_returned(sale.id, sale.data);
            END IF;
            kind := CASE WHEN share.price > 0 THEN 'returned_sale' ELSE 'sale' END;
            earned := CASE WHEN sale.data->>'customerId' = ANY (people)
                THEN COALESCE((sale.data->'loyalty'->>'earned')::numeric, 0) ELSE 0 END;
            redeemed := CASE WHEN sale.data->'loyalty'->>'redeemedBy' = ANY (people)
                THEN COALESCE((sale.data->'loyalty'->>'redeemed')::numeric, 0) ELSE 0 END;
            earned := earned - round(earned * share.points);
            redeemed := redeemed - round(redeemed * share.price);
            SELECT COALESCE(string_agg(reward->>'name', '، '), '') INTO note
            FROM jsonb_array_elements(COALESCE(sale.data->'loyalty'->'rewards', '[]')) reward;
        END IF;
        IF earned <> 0 OR redeemed <> 0 THEN
            RETURN NEXT;
        END IF;
    END LOOP;
    RETURN QUERY
        SELECT COALESCE(a.data->>'posId', ''), a.id, ''::text, (a.data->>'date')::bigint, 'manual'::text,
               GREATEST((a.data->>'points')::numeric, 0), GREATEST(-(a.data->>'points')::numeric, 0),
               concat_ws(' - ', a.data->>'reason', a.data->>'userName')
        FROM public."LoyaltyAdjustments" a
        WHERE a.data->>'posManagerId' = p_manager
          AND (a.data->>'member' = p_member OR a.data->>'customerId' = ANY (people));
END;
$$;

CREATE INDEX IF NOT EXISTS idx_loyalty_adjustments_store
    ON public."LoyaltyAdjustments" ((data->>'posManagerId'), (data->>'member'));

-- Every change to a member's points, oldest first, with the balance after it.
CREATE OR REPLACE FUNCTION public.loyalty_history(p_manager text, p_branch text, p_member text)
RETURNS TABLE (branch text, invoice_id text, bill_no text, at bigint, kind text,
               earned numeric, redeemed numeric, note text, balance numeric)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    entry record;
    lifetime numeric := (public.loyalty_settings(p_manager, p_branch)->>'expiryDays')::numeric * 86400000;
    now_ms bigint := (extract(epoch FROM now()) * 1000)::bigint;
    last_active bigint;
    total numeric := 0;
BEGIN
    FOR entry IN
        WITH cloud AS (
            SELECT e.* FROM public.loyalty_shared c
            CROSS JOIN LATERAL jsonb_to_recordset(
                CASE WHEN jsonb_typeof(c.data) = 'array' THEN c.data ELSE '[]' END) AS e(
                branch text, invoice_id text, bill_no text, at bigint, kind text,
                earned numeric, redeemed numeric, note text)
            WHERE c.m_id = p_manager AND c.member = p_member
        ), known AS (
            SELECT * FROM public.loyalty_entries(p_manager, p_member)
        )
        SELECT * FROM (
            SELECT * FROM known
            UNION ALL
            SELECT * FROM cloud WHERE NOT EXISTS (
                SELECT 1 FROM known WHERE known.invoice_id = cloud.invoice_id AND known.branch = cloud.branch)
        ) every ORDER BY every.at, every.invoice_id
    LOOP
        IF entry.kind = 'return' THEN
            -- The goods may be older than the program: never push into minus.
            entry.earned := GREATEST(entry.earned, -GREATEST(total, 0));
        ELSE
            IF lifetime > 0 AND total > 0 AND entry.at - last_active > lifetime THEN
                RETURN QUERY SELECT ''::text, ''::text, ''::text, (last_active + lifetime)::bigint, 'expired'::text,
                                    -total, 0::numeric, ''::text, 0::numeric;
                total := 0;
            END IF;
            last_active := entry.at;
        END IF;
        total := total + entry.earned - entry.redeemed;
        RETURN QUERY SELECT entry.branch, entry.invoice_id, entry.bill_no, entry.at, entry.kind,
                            entry.earned, entry.redeemed, entry.note, total;
    END LOOP;
    IF lifetime > 0 AND total > 0 AND now_ms - last_active > lifetime THEN
        RETURN QUERY SELECT ''::text, ''::text, ''::text, (last_active + lifetime)::bigint, 'expired'::text,
                            -total, 0::numeric, ''::text, 0::numeric;
    END IF;
END;
$$;

-- A member's points, and how many of them this database may spend now. The cloud
-- holds every branch (p_complete). A branch that has not heard from the cloud in the
-- last minutes spends only what was earned in the branch itself, because the rest
-- may already be spent elsewhere.
CREATE OR REPLACE FUNCTION public.loyalty_balance(p_manager text, p_branch text, p_member text, p_complete boolean,
                                                  OUT balance numeric, OUT spendable numeric, OUT fresh boolean)
LANGUAGE plpgsql STABLE AS $$
DECLARE
    elsewhere numeric;
BEGIN
    SELECT COALESCE((array_agg(h.balance ORDER BY h.position DESC))[1], 0),
           COALESCE(sum(h.earned - h.redeemed) FILTER (WHERE h.branch NOT IN ('', p_branch)), 0)
    INTO balance, elsewhere
    FROM public.loyalty_history(p_manager, p_branch, p_member) WITH ORDINALITY
         AS h(branch, invoice_id, bill_no, at, kind, earned, redeemed, note, balance, position);
    fresh := p_complete OR EXISTS (SELECT 1 FROM public.loyalty_shared
        WHERE m_id = p_manager AND member = p_member AND fetched_at > now() - interval '15 minutes');
    spendable := GREATEST(CASE WHEN fresh THEN balance ELSE LEAST(balance, balance - elsewhere) END, 0);
END;
$$;

-- What a branch asks the cloud for: the store's rules, and the member's points
-- outside that branch. Points an admin changed are kept on the cloud only.
CREATE OR REPLACE FUNCTION public.loyalty_export(p_manager text, p_branch text, p_member text)
RETURNS jsonb LANGUAGE sql STABLE AS $$
    SELECT jsonb_build_object(
        'rules', public.loyalty_rules(p_manager, p_branch),
        'entries', COALESCE((SELECT jsonb_agg(to_jsonb(e)) FROM public.loyalty_entries(p_manager, p_member) e
                             WHERE e.branch <> p_branch OR e.kind = 'manual'), '[]'));
$$;

CREATE OR REPLACE FUNCTION public.loyalty_import(p_manager text, p_member text, p_shared jsonb)
RETURNS void LANGUAGE sql AS $$
    INSERT INTO public.loyalty_shared (m_id, member, data, fetched_at)
    SELECT p_manager, member, data, now() FROM (VALUES
        ('', p_shared->'rules'), (p_member, p_shared->'entries')) AS part(member, data)
    WHERE jsonb_typeof(data) IN ('object', 'array') AND p_manager <> ''
      AND (member = '') = (jsonb_typeof(data) = 'object')
    ON CONFLICT (m_id, member) DO UPDATE SET data = EXCLUDED.data, fetched_at = EXCLUDED.fetched_at;
$$;

-- Checks points a cashier wants to spend on an invoice about to be saved, and holds
-- the member until the transaction ends. Returns a refusal, or null when accepted.
-- p_points is the total, p_rewards the free items in it: [{id, quantity}].
CREATE OR REPLACE FUNCTION public.loyalty_refusal(p_manager text, p_branch text, p_invoice jsonb,
                                                  p_points numeric, p_rewards jsonb, p_complete boolean)
RETURNS text LANGUAGE plpgsql AS $$
DECLARE
    settings jsonb;
    customer text := COALESCE(p_invoice->>'customerId', '');
    member text;
    saved jsonb;
    kept numeric := 0;
    account record;
    reward record;
    gifts jsonb := '[]';
    gift_points numeric := 0;
    gift_value numeric := 0;
    cash_points numeric;
    worth numeric;
    others numeric;
BEGIN
    PERFORM set_config('magic_pos.loyalty_spend', '', true);
    IF p_points IS NULL OR p_invoice->>'type' IN ('3', '11') THEN
        RETURN NULL;
    END IF;
    IF p_points = 0 THEN
        PERFORM set_config('magic_pos.loyalty_spend', '{"redeemed": 0, "discount": 0, "rewards": []}', true);
        RETURN NULL;
    END IF;
    IF p_points < 0 OR p_points <> trunc(p_points) THEN
        RETURN 'عدد النقاط غير صالح.';
    END IF;
    IF customer = '' THEN
        RETURN 'اختر العميل قبل استخدام النقاط.';
    END IF;
    member := public.loyalty_member(customer);
    PERFORM pg_advisory_xact_lock(hashtextextended('loyalty:' || p_manager || ':' || member, 0));
    SELECT data INTO saved FROM public."CashInvoices" WHERE id = NULLIF(p_invoice->>'id', '');
    IF saved->'loyalty'->>'redeemedBy' = customer AND saved->>'type' NOT IN ('2', '3', '11') THEN
        kept := COALESCE((saved->'loyalty'->>'redeemed')::numeric, 0);
        -- Points this invoice already holds were checked when it was first saved.
        IF kept = p_points THEN
            RETURN NULL;
        END IF;
    END IF;
    settings := public.loyalty_settings(p_manager, p_branch);
    IF settings->>'enabled' <> 'true' THEN
        RETURN 'نقاط الولاء غير مفعّلة.';
    END IF;
    SELECT * INTO account FROM public.loyalty_balance(p_manager, p_branch, member, p_complete);
    IF p_points > account.spendable + kept THEN
        IF p_points <= account.balance + kept THEN
            RETURN 'السيرفر الرئيسي غير متصل. يمكن الآن استخدام ' || account.spendable + kept || ' نقطة فقط.';
        END IF;
        RETURN 'رصيد العميل ' || GREATEST(account.balance + kept, 0) || ' نقطة فقط.';
    END IF;
    FOR reward IN
        SELECT asked.id, sum(asked.quantity) AS quantity
        FROM jsonb_to_recordset(COALESCE(p_rewards, '[]')) AS asked(id text, quantity numeric) GROUP BY 1
    LOOP
        DECLARE
            gift jsonb;
            sold numeric;
            total numeric;
        BEGIN
            SELECT g INTO gift FROM jsonb_array_elements(settings->'rewards') g WHERE g->>'id' = reward.id LIMIT 1;
            IF gift IS NULL OR NOT COALESCE(public.warehouse_decimal(gift->>'points') > 0, false)
               OR reward.quantity IS NULL OR reward.quantity < 1 OR reward.quantity <> trunc(reward.quantity) THEN
                RETURN 'الهدية لم تعد متاحة. أعد اختيار النقاط.';
            END IF;
            SELECT sum(public.warehouse_decimal(line->>'quantity')), sum(public.warehouse_decimal(line->>'totalPrice'))
            INTO sold, total FROM jsonb_array_elements(p_invoice->'cartItems') line
            WHERE public.loyalty_names(gift, line);
            IF COALESCE(sold, 0) < reward.quantity THEN
                RETURN 'أضف ' || (gift->>'name') || ' إلى الفاتورة قبل صرفها كهدية.';
            END IF;
            gift_points := gift_points + public.warehouse_decimal(gift->>'points') * reward.quantity;
            gift_value := gift_value + round(total * reward.quantity / sold, 3);
            gifts := gifts || jsonb_build_object('id', reward.id, 'name', gift->>'name',
                'quantity', reward.quantity, 'points', public.warehouse_decimal(gift->>'points') * reward.quantity);
        END;
    END LOOP;
    cash_points := p_points - gift_points;
    IF cash_points < 0 OR (gift_points > 0 AND gift_value <= 0) THEN
        RETURN 'قواعد النقاط تغيّرت. أعد اختيار النقاط.';
    END IF;
    worth := 0;
    IF cash_points > 0 THEN
        IF settings->>'discount' <> 'true' THEN
            RETURN 'النقاط تُصرف كهدايا فقط، وليس كخصم.';
        END IF;
        IF cash_points < (settings->>'minRedeem')::numeric THEN
            RETURN 'أقل عدد نقاط يمكن استخدامه كخصم هو ' || (settings->>'minRedeem') || '.';
        END IF;
        worth := public.loyalty_value(cash_points, (settings->>'pointsForDinar')::numeric);
    END IF;
    others := public.loyalty_discount(p_invoice) - worth - gift_value;
    IF worth + gift_value <= 0 OR others < -0.0015 THEN
        RETURN 'قيمة النقاط لا تطابق خصم الفاتورة. أعد اختيار النقاط.';
    END IF;
    IF worth > 0 AND worth > (public.loyalty_goods(p_invoice) - GREATEST(others, 0) - gift_value)
               * (settings->>'maxPercent')::numeric / 100 + 0.0015 THEN
        RETURN 'النقاط تتجاوز الحد المسموح من قيمة الفاتورة.';
    END IF;
    IF public.loyalty_discount(p_invoice) > public.loyalty_goods(p_invoice) + 0.0015 THEN
        RETURN 'الخصم أكبر من قيمة الفاتورة. أعد اختيار النقاط.';
    END IF;
    PERFORM set_config('magic_pos.loyalty_spend', jsonb_build_object(
        'redeemed', p_points, 'discount', worth + gift_value, 'rewards', gifts)::text, true);
    RETURN NULL;
END;
$$;

-- The whole store: what its customers still hold, largest balance first.
CREATE OR REPLACE FUNCTION public.loyalty_report(p_manager text, p_branch text)
RETURNS TABLE (member text, name text, phone text, balance numeric,
               earned numeric, redeemed numeric, expired numeric, last_at bigint)
LANGUAGE sql STABLE AS $$
    WITH touched AS (
        SELECT data->>'customerId' AS id FROM public."CashInvoices"
        WHERE data ? 'loyalty' AND data->>'posManagerId' = p_manager
        UNION
        SELECT data->'loyalty'->>'redeemedBy' FROM public."CashInvoices"
        WHERE data ? 'loyalty' AND data->>'posManagerId' = p_manager
    ), members AS (
        SELECT public.loyalty_member(id) AS member FROM touched WHERE COALESCE(id, '') <> ''
        UNION
        SELECT data->>'member' FROM public."LoyaltyAdjustments" WHERE data->>'posManagerId' = p_manager
    )
    SELECT m.member, COALESCE(who.name, ''), COALESCE(who.phone, ''), h.balance, h.earned, h.redeemed, h.expired, h.last_at
    FROM members m
    CROSS JOIN LATERAL (
        SELECT (array_agg(x.balance ORDER BY x.position DESC))[1] AS balance,
               sum(x.earned) FILTER (WHERE x.kind <> 'expired') AS earned, sum(x.redeemed) AS redeemed,
               COALESCE(-sum(x.earned) FILTER (WHERE x.kind = 'expired'), 0) AS expired,
               max(x.at) FILTER (WHERE x.kind <> 'expired') AS last_at
        FROM public.loyalty_history(p_manager, p_branch, m.member) WITH ORDINALITY
             AS x(branch, invoice_id, bill_no, at, kind, earned, redeemed, note, balance, position)
    ) h
    LEFT JOIN LATERAL (
        SELECT c.data->>'name' AS name, c.data->>'phone' AS phone FROM public."Customers" c
        WHERE c.id = substr(m.member, 2) AND m.member LIKE '#%'
           OR c.data->>'posManagerId' = p_manager AND public.loyalty_phone(c.data->>'phone') = m.member
        ORDER BY c.id LIMIT 1
    ) who ON true
    WHERE h.balance IS NOT NULL
    ORDER BY h.balance DESC;
$$;

REVOKE EXECUTE ON FUNCTION public.loyalty_refusal(text, text, jsonb, numeric, jsonb, boolean) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.loyalty_import(text, text, jsonb) FROM PUBLIC;
COMMIT;

-- panel_update.sql
-- Stores control panel: branch sync status and the log of panel actions.
-- Safe to re-run. Needed on the cloud database.
BEGIN;

-- Created by the applications on first use; the panel may run before that.
CREATE TABLE IF NOT EXISTS public."Users" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS public."PointOfSales" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS public."PosEmps" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS public."UsersPermissions" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS public."POS_settings" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS public."Sessions" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);
CREATE TABLE IF NOT EXISTS public."CashInvoices" (id text PRIMARY KEY, data jsonb, updated_at timestamp DEFAULT CURRENT_TIMESTAMP);

CREATE TABLE IF NOT EXISTS public.panel_branch_status (
    branch_id text PRIMARY KEY,
    manager_id text NOT NULL,
    -- Last cloud change the branch's main device has finished with.
    download_cursor bigint,
    last_seen timestamptz,
    report jsonb,
    reported_at timestamptz
);

CREATE TABLE IF NOT EXISTS public.panel_actions (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    created_at timestamptz NOT NULL DEFAULT now(),
    action text NOT NULL,
    manager_id text,
    details jsonb NOT NULL DEFAULT '{}'::jsonb
);

-- Finds a branch's latest invoice without reading the whole table.
CREATE INDEX IF NOT EXISTS idx_cash_invoices_branch_date
    ON public."CashInvoices" ((data->>'posId'), (data->>'date'));

-- Fills a new branch's settings and counters (same as the unified script).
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

COMMIT;

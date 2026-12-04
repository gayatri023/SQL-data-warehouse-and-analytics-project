/*------------------------------------------------------------------------------
  DATA WAREHOUSE ETL | BRONZE TO SILVER LOAD PROCEDURE
  ------------------------------------------------------------------------------
  Procedure : silver.load_bronze_to_silver
  Purpose   : Refresh the Silver layer from the Bronze source tables.
  Load type : Full refresh

  Operational notes
    - Silver target tables must already exist with compatible column names and
      data types. This procedure does not create or alter table structures.
    - silver.crm_sales_details.sls_sales and sls_price should be DECIMAL(18,2)
      to preserve fractional values produced by price derivation.
    - TRUNCATE TABLE is used for full refreshes. It requires that the target
      tables are not referenced by foreign keys.
    - All six table loads are part of one transaction. A failure in any load
      rolls back the complete refresh.
    - Source Bronze tables are read only; all transformations are applied
      while loading into Silver.

  Transformation rules retained from the project
    - CRM customer duplicates: retain the latest record by cst_create_date.
    - Product cost: NULL or negative values are loaded as 0.
    - Product end date: day before the next version's start date for the same
      product key; the latest version has a NULL end date.
    - Sales dates: convert YYYYMMDD values; invalid dates or dates outside
      1900-01-01 through 2050-01-01 are loaded as NULL.
    - Sales price: negative values are made positive; NULL/zero prices are
      derived from positive sales and quantity when possible.
    - Sales amount: invalid/missing/non-positive amounts are recalculated from
      quantity and normalized price when both are usable; otherwise NULL.
    - ERP customer birth date: values before 1924-01-01 or after today are NULL.
    - ERP location customer IDs: remove hyphens to align with CRM customer keys.
    - ERP country codes: DE -> Germany; US/USA -> United States.
==============================================================================*/

CREATE OR ALTER PROCEDURE silver.load_bronze_to_silver
AS
BEGIN
    SET NOCOUNT ON;
    SET XACT_ABORT ON;

    DECLARE @RowsLoaded BIGINT;
    DECLARE @LoadStartedAt DATETIME2(0) = SYSDATETIME();

    BEGIN TRY
        /*------------------------------------------------------------------
          Validate target availability before starting the refresh.
        ------------------------------------------------------------------*/
        IF OBJECT_ID('silver.crm_cust_info', 'U') IS NULL
        BEGIN
            ;THROW 51001, 'Required target table silver.crm_cust_info does not exist.', 1;
        END;

        IF OBJECT_ID('silver.crm_prd_info', 'U') IS NULL
        BEGIN
            ;THROW 51002, 'Required target table silver.crm_prd_info does not exist.', 1;
        END;

        IF OBJECT_ID('silver.crm_sales_details', 'U') IS NULL
        BEGIN
            ;THROW 51003, 'Required target table silver.crm_sales_details does not exist.', 1;
        END;

        IF OBJECT_ID('silver.erp_cust_az12', 'U') IS NULL
        BEGIN
            ;THROW 51004, 'Required target table silver.erp_cust_az12 does not exist.', 1;
        END;

        IF OBJECT_ID('silver.erp_loc_a101', 'U') IS NULL
        BEGIN
            ;THROW 51005, 'Required target table silver.erp_loc_a101 does not exist.', 1;
        END;

        IF OBJECT_ID('silver.erp_px_cat_g1v2', 'U') IS NULL
        BEGIN
            ;THROW 51006, 'Required target table silver.erp_px_cat_g1v2 does not exist.', 1;
        END;

        /*------------------------------------------------------------------
          Confirm all Bronze source tables are available.
        ------------------------------------------------------------------*/
        IF OBJECT_ID('bronze.crm_cust_info', 'U') IS NULL
        BEGIN
            ;THROW 51101, 'Source table bronze.crm_cust_info does not exist.', 1;
        END;

        IF OBJECT_ID('bronze.crm_prd_info', 'U') IS NULL
        BEGIN
            ;THROW 51102, 'Source table bronze.crm_prd_info does not exist.', 1;
        END;

        IF OBJECT_ID('bronze.crm_sales_details', 'U') IS NULL
        BEGIN
            ;THROW 51103, 'Source table bronze.crm_sales_details does not exist.', 1;
        END;

        IF OBJECT_ID('bronze.erp_cust_az12', 'U') IS NULL
        BEGIN
            ;THROW 51104, 'Source table bronze.erp_cust_az12 does not exist.', 1;
        END;

        IF OBJECT_ID('bronze.erp_loc_a101', 'U') IS NULL
        BEGIN
            ;THROW 51105, 'Source table bronze.erp_loc_a101 does not exist.', 1;
        END;

        IF OBJECT_ID('bronze.erp_px_cat_g1v2', 'U') IS NULL
        BEGIN
            ;THROW 51106, 'Source table bronze.erp_px_cat_g1v2 does not exist.', 1;
        END;

        BEGIN TRANSACTION;

        PRINT 'Bronze-to-Silver full refresh started.';

        /*==================================================================
          01. CRM CUSTOMER
          Target: silver.crm_cust_info
          - Exclude rows without a customer ID.
          - Retain the latest row for each customer ID.
          - Trim customer names and standardize marital status and gender.
        ==================================================================*/
        TRUNCATE TABLE silver.crm_cust_info;

        ;WITH ranked_customers AS
        (
            SELECT
                cst_id,
                cst_key,
                cst_firstname,
                cst_lastname,
                cst_marital_status,
                cst_gndr,
                cst_create_date,
                ROW_NUMBER() OVER
                (
                    PARTITION BY cst_id
                    ORDER BY cst_create_date DESC
                ) AS record_rank
            FROM bronze.crm_cust_info
            WHERE cst_id IS NOT NULL
        )
        INSERT INTO silver.crm_cust_info
        (
            cst_id,
            cst_key,
            cst_firstname,
            cst_lastname,
            cst_marital_status,
            cst_gndr,
            cst_create_date
        )
        SELECT
            cst_id,
            cst_key,
            TRIM(cst_firstname),
            TRIM(cst_lastname),
            CASE UPPER(TRIM(cst_marital_status))
                WHEN 'S' THEN 'Single'
                WHEN 'M' THEN 'Married'
                ELSE 'n/a'
            END,
            CASE UPPER(TRIM(cst_gndr))
                WHEN 'F' THEN 'Female'
                WHEN 'M' THEN 'Male'
                ELSE 'n/a'
            END,
            cst_create_date
        FROM ranked_customers
        WHERE record_rank = 1;

        SET @RowsLoaded = @@ROWCOUNT;
        PRINT CONCAT('silver.crm_cust_info | rows loaded: ', @RowsLoaded);

        /*==================================================================
          02. CRM PRODUCT
          Target: silver.crm_prd_info
          - Derive category ID and product key from the source product key.
          - Normalize missing/negative cost and map product-line codes.
          - Derive product-version end dates using the next start date.
        ==================================================================*/
        TRUNCATE TABLE silver.crm_prd_info;

        ;WITH product_versions AS
        (
            SELECT
                prd_id,
                prd_key,
                prd_nm,
                prd_cost,
                prd_line,
                CAST(prd_start_dt AS DATE) AS prd_start_dt,
                LEAD(CAST(prd_start_dt AS DATE)) OVER
                (
                    PARTITION BY prd_key
                    ORDER BY CAST(prd_start_dt AS DATE)
                ) AS next_prd_start_dt
            FROM bronze.crm_prd_info
        )
        INSERT INTO silver.crm_prd_info
        (
            prd_id,
            cat_id,
            prd_key,
            prd_nm,
            prd_cost,
            prd_line,
            prd_start_dt,
            prd_end_dt
        )
        SELECT
            prd_id,
            REPLACE(SUBSTRING(prd_key, 1, 5), '-', '_'),
            SUBSTRING(prd_key, 7, LEN(prd_key)),
            TRIM(prd_nm),
            CASE
                WHEN prd_cost IS NULL OR prd_cost < 0 THEN 0
                ELSE prd_cost
            END,
            CASE UPPER(TRIM(prd_line))
                WHEN 'M' THEN 'Mountain'
                WHEN 'R' THEN 'Road'
                WHEN 'S' THEN 'Other Sales'
                WHEN 'T' THEN 'Touring'
                ELSE 'n/a'
            END,
            prd_start_dt,
            CASE
                WHEN next_prd_start_dt IS NOT NULL
                    THEN DATEADD(DAY, -1, next_prd_start_dt)
                ELSE NULL
            END
        FROM product_versions;

        SET @RowsLoaded = @@ROWCOUNT;
        PRINT CONCAT('silver.crm_prd_info | rows loaded: ', @RowsLoaded);

        /*==================================================================
          03. CRM SALES DETAILS
          Target: silver.crm_sales_details
          - Convert YYYYMMDD date keys; invalid/out-of-range dates become NULL.
          - Normalize negative, missing and zero prices.
          - Recalculate invalid sales amounts when quantity and price are usable.
        ==================================================================*/
        TRUNCATE TABLE silver.crm_sales_details;

        ;WITH source_dates AS
        (
            SELECT
                sls_ord_num,
                sls_prd_key,
                sls_cust_id,
                TRY_CONVERT(DATE, CONVERT(VARCHAR(20), sls_order_dt), 112) AS order_date,
                TRY_CONVERT(DATE, CONVERT(VARCHAR(20), sls_ship_dt), 112) AS ship_date,
                TRY_CONVERT(DATE, CONVERT(VARCHAR(20), sls_due_dt), 112) AS due_date,
                sls_sales,
                sls_quantity,
                sls_price
            FROM bronze.crm_sales_details
        ),
        normalized_dates AS
        (
            SELECT
                sls_ord_num,
                sls_prd_key,
                sls_cust_id,
                CASE WHEN order_date BETWEEN '19000101' AND '20500101'
                     THEN order_date ELSE NULL END AS sls_order_dt,
                CASE WHEN ship_date BETWEEN '19000101' AND '20500101'
                     THEN ship_date ELSE NULL END AS sls_ship_dt,
                CASE WHEN due_date BETWEEN '19000101' AND '20500101'
                     THEN due_date ELSE NULL END AS sls_due_dt,
                sls_sales,
                sls_quantity,
                sls_price
            FROM source_dates
        ),
        normalized_price AS
        (
            SELECT
                *,
                CASE
                    WHEN sls_price < 0
                        THEN ABS(CONVERT(DECIMAL(18,2), sls_price))
                    WHEN sls_price IS NULL OR sls_price = 0
                        THEN CASE
                            WHEN sls_sales > 0 AND sls_quantity > 0
                                THEN CONVERT(DECIMAL(18,2), sls_sales)
                                     / NULLIF(sls_quantity, 0)
                            ELSE NULL
                        END
                    ELSE CONVERT(DECIMAL(18,2), sls_price)
                END AS normalized_sls_price
            FROM normalized_dates
        )
        INSERT INTO silver.crm_sales_details
        (
            sls_ord_num,
            sls_prd_key,
            sls_cust_id,
            sls_order_dt,
            sls_ship_dt,
            sls_due_dt,
            sls_sales,
            sls_quantity,
            sls_price
        )
        SELECT
            sls_ord_num,
            sls_prd_key,
            sls_cust_id,
            sls_order_dt,
            sls_ship_dt,
            sls_due_dt,
            CASE
                WHEN sls_quantity IS NULL OR sls_quantity <= 0 THEN NULL
                WHEN normalized_sls_price IS NULL THEN NULL
                WHEN sls_sales IS NULL
                  OR sls_sales <= 0
                  OR CONVERT(DECIMAL(18,2), sls_sales)
                     <> CONVERT(DECIMAL(18,2), sls_quantity) * normalized_sls_price
                    THEN CONVERT(DECIMAL(18,2), sls_quantity) * normalized_sls_price
                ELSE CONVERT(DECIMAL(18,2), sls_sales)
            END,
            sls_quantity,
            normalized_sls_price
        FROM normalized_price;

        SET @RowsLoaded = @@ROWCOUNT;
        PRINT CONCAT('silver.crm_sales_details | rows loaded: ', @RowsLoaded);

        /*==================================================================
          04. ERP CUSTOMER
          Target: silver.erp_cust_az12
          - Remove the NAS prefix from customer IDs where present.
          - Set birth dates outside the approved project range to NULL.
          - Standardize gender values.
        ==================================================================*/
        TRUNCATE TABLE silver.erp_cust_az12;

        INSERT INTO silver.erp_cust_az12
        (
            cid,
            bdate,
            gen
        )
        SELECT
            CASE
                WHEN UPPER(LEFT(TRIM(cid), 3)) = 'NAS'
                    THEN SUBSTRING(TRIM(cid), 4, LEN(TRIM(cid)))
                ELSE TRIM(cid)
            END,
            CASE
                WHEN bdate < '19240101'
                  OR bdate > CONVERT(DATE, GETDATE()) THEN NULL
                ELSE bdate
            END,
            CASE
                WHEN UPPER(TRIM(gen)) IN ('F', 'FEMALE') THEN 'Female'
                WHEN UPPER(TRIM(gen)) IN ('M', 'MALE') THEN 'Male'
                ELSE 'n/a'
            END
        FROM bronze.erp_cust_az12;

        SET @RowsLoaded = @@ROWCOUNT;
        PRINT CONCAT('silver.erp_cust_az12 | rows loaded: ', @RowsLoaded);

        /*==================================================================
          05. ERP LOCATION
          Target: silver.erp_loc_a101
          - Remove hyphens from ERP customer IDs to align with CRM customer keys.
          - Standardize the Germany and United States country codes.
          - Convert missing country values to 'n/a'.
        ==================================================================*/
        TRUNCATE TABLE silver.erp_loc_a101;

        INSERT INTO silver.erp_loc_a101
        (
            cid,
            cntry
        )
        SELECT
            REPLACE(TRIM(cid), '-', ''),
            CASE
                WHEN UPPER(TRIM(cntry)) = 'DE' THEN 'Germany'
                WHEN UPPER(TRIM(cntry)) IN ('US', 'USA') THEN 'United States'
                WHEN cntry IS NULL OR TRIM(cntry) = '' THEN 'n/a'
                ELSE TRIM(cntry)
            END
        FROM bronze.erp_loc_a101;

        SET @RowsLoaded = @@ROWCOUNT;
        PRINT CONCAT('silver.erp_loc_a101 | rows loaded: ', @RowsLoaded);

        /*==================================================================
          06. ERP PRODUCT CATEGORY
          Target: silver.erp_px_cat_g1v2
          - Trim category, subcategory and maintenance values.
          - Preserve maintenance codes; no approved code mapping was supplied.
        ==================================================================*/
        TRUNCATE TABLE silver.erp_px_cat_g1v2;

        INSERT INTO silver.erp_px_cat_g1v2
        (
            id,
            cat,
            subcat,
            maintenance
        )
        SELECT
            id,
            TRIM(cat),
            TRIM(subcat),
            TRIM(maintenance)
        FROM bronze.erp_px_cat_g1v2;

        SET @RowsLoaded = @@ROWCOUNT;
        PRINT CONCAT('silver.erp_px_cat_g1v2 | rows loaded: ', @RowsLoaded);

        COMMIT TRANSACTION;

        PRINT CONCAT(
            'Bronze-to-Silver full refresh completed successfully. Started: ',
            CONVERT(VARCHAR(19), @LoadStartedAt, 120),
            '; completed: ',
            CONVERT(VARCHAR(19), SYSDATETIME(), 120)
        );
    END TRY
    BEGIN CATCH
        IF XACT_STATE() <> 0
            ROLLBACK TRANSACTION;

        PRINT 'Bronze-to-Silver load failed. The transaction was rolled back.';
        THROW;
    END CATCH;
END;
GO

/*==============================================================================
  PROCEDURE EXECUTION
  Run this statement whenever a full Bronze-to-Silver refresh is required.
==============================================================================*/
EXEC silver.load_bronze_to_silver;
GO

/*==============================================================================
  POST-LOAD VALIDATION
  Execute after the procedure completes. Returned exceptions require review.
==============================================================================*/

-- CRM customer: customer ID should be populated and unique.
SELECT cst_id, COUNT(*) AS record_count
FROM silver.crm_cust_info
GROUP BY cst_id
HAVING cst_id IS NULL OR COUNT(*) > 1;

-- CRM product: product ID should be populated and unique.
SELECT prd_id, COUNT(*) AS record_count
FROM silver.crm_prd_info
GROUP BY prd_id
HAVING prd_id IS NULL OR COUNT(*) > 1;

-- CRM sales: inspect invalid dates, quantities and monetary relationships.
SELECT
    sls_ord_num,
    sls_order_dt,
    sls_ship_dt,
    sls_due_dt,
    sls_sales,
    sls_quantity,
    sls_price
FROM silver.crm_sales_details
WHERE sls_order_dt IS NULL
   OR sls_ship_dt IS NULL
   OR sls_due_dt IS NULL
   OR sls_order_dt > sls_ship_dt
   OR sls_order_dt > sls_due_dt
   OR sls_quantity IS NULL
   OR sls_quantity <= 0
   OR sls_sales IS NULL
   OR sls_price IS NULL
   OR sls_sales <> CONVERT(DECIMAL(18,2), sls_quantity) * sls_price;

-- ERP customer: inspect birth dates and standardized gender values.
SELECT DISTINCT bdate
FROM silver.erp_cust_az12
WHERE bdate < '19240101'
   OR bdate > CONVERT(DATE, GETDATE());

SELECT DISTINCT gen
FROM silver.erp_cust_az12
ORDER BY gen;

-- ERP location: customer IDs should match CRM customer keys after normalization.
SELECT l.cid, l.cntry
FROM silver.erp_loc_a101 AS l
WHERE l.cid IS NOT NULL
  AND NOT EXISTS
  (
      SELECT 1
      FROM silver.crm_cust_info AS c
      WHERE TRIM(c.cst_key) = l.cid
  );

-- ERP product category: category ID should be populated and unique.
SELECT id, COUNT(*) AS record_count
FROM silver.erp_px_cat_g1v2
GROUP BY id
HAVING id IS NULL OR COUNT(*) > 1;

-- Silver layer load summary.
SELECT 'silver.crm_cust_info' AS table_name, COUNT_BIG(*) AS row_count
FROM silver.crm_cust_info
UNION ALL
SELECT 'silver.crm_prd_info', COUNT_BIG(*)
FROM silver.crm_prd_info
UNION ALL
SELECT 'silver.crm_sales_details', COUNT_BIG(*)
FROM silver.crm_sales_details
UNION ALL
SELECT 'silver.erp_cust_az12', COUNT_BIG(*)
FROM silver.erp_cust_az12
UNION ALL
SELECT 'silver.erp_loc_a101', COUNT_BIG(*)
FROM silver.erp_loc_a101
UNION ALL
SELECT 'silver.erp_px_cat_g1v2', COUNT_BIG(*)
FROM silver.erp_px_cat_g1v2
ORDER BY table_name;
GO

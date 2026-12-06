/* =====================================================================================================
   LTA REPORT - POWER BI HISTORY TABLES (SQL Server / T-SQL)
   Same logic and filters as the SAS-to-SQL pipeline, but calculated for EVERY month in the look-back window,
   not just the latest snapshot. Aggregates only - no account numbers leave this script.

   HOW TO RUN: change the two numbers in the first statement, then run the whole script (SSMS or the notebook).
     LatestMonth = first day of the latest snapshot month (as for the SAS &monthend)
     Snapshots   = how many monthly snapshots to produce (the Word report shows 14 months; 12 or 14 is typical)
   The script reads  Snapshots + 47  months of the fact table (it needs the 48-month history behind the oldest snapshot).
   Result sets at the bottom: dim_month, fact_lta, fact_movements, fact_book, fact_rag.
   ===================================================================================================== */

SELECT  CAST('2026-11-01' AS DATE) AS LatestMonth
      , 14 AS Snapshots
      , 48 AS RunWindow           /* SAS &max - do not change */
INTO    #p;

/* month list: offset 0 = latest month; enough months behind the oldest snapshot for the 48-month run window */
WITH n AS (
    SELECT 0 AS MonthOffset
    UNION ALL
    SELECT n.MonthOffset+1 FROM n CROSS JOIN #p p WHERE n.MonthOffset+1 < p.Snapshots+p.RunWindow-1
)
SELECT  n.MonthOffset
      , DATEADD(MONTH,-n.MonthOffset,p.LatestMonth) AS MonthStart
      , CAST(YEAR(DATEADD(MONTH,-n.MonthOffset,p.LatestMonth))*100+MONTH(DATEADD(MONTH,-n.MonthOffset,p.LatestMonth)) AS VARCHAR(6)) AS Yyyymm
INTO    #months
FROM    n CROSS JOIN #p p
OPTION (MAXRECURSION 200);

/* ---- one pass over the fact table: one row per account per month (filters identical to the SAS) ---- */
SELECT  mo.MonthOffset
      , CASE WHEN lu.Allocated_AccountNumber IS NOT NULL THEN lu.Allocated_AccountNumber ELSE da.AccountNumber END AS AccountNumber
      , da.AccountStartDate
      , da.AccountEndDate
      , dm.BatchDate
      , fma.CapitalBalanceLive
      , CASE WHEN dc.CompanyName IN ('Amber Homeloans Ltd','North Yorkshire Mortgages') AND fma.StandardArrearsAmount>0 THEN fma.StandardArrearsAmount
             WHEN dc.CompanyName IN ('Skipton Building Society') AND fma.ContractualArrearsAmount>0 THEN fma.ContractualArrearsAmount
             ELSE 0 END AS ArrAmt
      , CASE WHEN dc.CompanyName IN ('Amber Homeloans Ltd','North Yorkshire Mortgages') THEN fma.StandardArrearsInMonths
             WHEN dc.CompanyName IN ('Skipton Building Society') THEN fma.ContractualArrearsInMonths END AS MIARaw
      , CASE WHEN das.AccountStatus='Possession' THEN 1 ELSE 0 END AS Pos
      , CASE WHEN dpd.CalendarYear*100+dpd.CalendarMonthNumber=dm.CalendarMonthYear THEN 1 ELSE 0 END AS RepLM
INTO    #fm
FROM    P_DW.dbo.factMortgageAccountMonthSS fma
INNER JOIN P_DW.dbo.dimAccount da         ON fma.FK_Account = da.PK_Account
INNER JOIN P_DW.dbo.dimCompany dc         ON fma.FK_Company = dc.PK_Company
INNER JOIN P_DW.dbo.dimAccountStates das  ON fma.FK_AccountStates = das.PK_AccountStates
INNER JOIN P_DW.dbo.dimProduct dp         ON fma.FK_CurrentMortgageProduct = dp.PK_Product
INNER JOIN P_DW.dbo.dimMonth dm           ON fma.FK_SnapshotDate = dm.PK_Month
INNER JOIN #months mo                     ON dm.CalendarMonthYear = mo.Yyyymm
LEFT JOIN  P_DW.dbo.dimDate dpd           ON fma.FK_PossessionDate = dpd.PK_Date
LEFT JOIN  P_ODS.reference.AHLNYMMigratedAccounts lu
       ON  da.AccountPool = lu.AHLNYM_PoolID AND da.AccountNumber = lu.AHLNYM_AccountNumber
WHERE   dc.CompanyName IN ('Skipton Building Society','Amber Homeloans Ltd','North Yorkshire Mortgages')
AND     da.AccountPool<>'DRC00001'
AND     da.AccountSubType='Primary'
AND     da.CurrentAccountClassification<>'Pure Commercial'
AND     da.AccountStartDate IS NOT NULL
AND     dp.ProductCode NOT IN ('MIN01','HOM10','HM120','HM121','HM122','HM123','HM124','HM125')
AND     (das.AccountStatus IN ('Live','Possession') OR
        (da.AccountEndDate IS NOT NULL AND YEAR(da.AccountEndDate)*100+MONTH(da.AccountEndDate)=dm.CalendarMonthYear));

/* month-level flags (the SAS Y/N columns as 1/0) */
SELECT  f.MonthOffset, f.AccountNumber, f.Pos, f.ArrAmt
      , CASE WHEN f.CapitalBalanceLive<=0 THEN 0 ELSE f.CapitalBalanceLive END AS Bal
      , CASE WHEN f.MIARaw>=1 THEN 1 ELSE 0 END AS M1P
      , CASE WHEN f.MIARaw>=3 THEN 1 ELSE 0 END AS M3P
      , CASE WHEN f.MIARaw>=6 THEN 1 ELSE 0 END AS M6P
      , CASE WHEN f.CapitalBalanceLive>0 AND f.ArrAmt>0 AND ROUND((f.ArrAmt/f.CapitalBalanceLive)*100,6)>=0.8333 THEN 1 ELSE 0 END AS R1P
      , CASE WHEN f.CapitalBalanceLive>0 AND f.ArrAmt>0 AND ROUND((f.ArrAmt/f.CapitalBalanceLive)*100,6)>=2.4999 THEN 1 ELSE 0 END AS R3P
      , CASE WHEN f.CapitalBalanceLive>0 AND f.ArrAmt>0 AND ROUND((f.ArrAmt/f.CapitalBalanceLive)*100,6)>=4.9998 THEN 1 ELSE 0 END AS R6P
INTO    #hist
FROM    #fm f;

/* ---- unbroken runs ("islands") of consecutive flagged months per account and series.
   Lo..Hi = month offsets of the run. For a snapshot at offset S that is flagged, the SAS "Dur" is Hi-S+1 (months in the run back from S),
   capped at the 48-month window exactly as the SAS 48-character string was. ---- */
SELECT  g.AccountNumber, g.Series, MIN(g.MonthOffset) AS Lo, MAX(g.MonthOffset) AS Hi
INTO    #isl
FROM   (SELECT y.AccountNumber, y.Series, y.MonthOffset
             , y.MonthOffset - ROW_NUMBER() OVER (PARTITION BY y.AccountNumber, y.Series ORDER BY y.MonthOffset) AS Grp
        FROM  (SELECT DISTINCT h.AccountNumber, h.MonthOffset, s.Series
               FROM   #hist h
               CROSS APPLY (VALUES ('M1P',h.M1P),('M3P',h.M3P),('M6P',h.M6P),('R1P',h.R1P),('R3P',h.R3P),('R6P',h.R6P)) s(Series,Flag)
               WHERE  s.Flag=1) y) g
GROUP BY g.AccountNumber, g.Series, g.Grp;

/* ---- snapshot population: every account present in each of the Snapshots months ---- */
SELECT  f.MonthOffset AS S, f.AccountNumber
      , f.Pos AS Repossessed, f.RepLM
      , CASE WHEN f.CapitalBalanceLive<=0 THEN 0 ELSE f.CapitalBalanceLive END AS Bal1
      , CASE WHEN x.AgeYears>=3 AND f.CapitalBalanceLive>0 THEN 1 ELSE 0 END AS Mature
      , CASE WHEN x.AgeYears>=3 AND f.CapitalBalanceLive>0 THEN f.CapitalBalanceLive ELSE 0 END AS MatureBal
      , h1.Bal AS Bal2          /* balance one month earlier (NULL if the account was not there) */
      , h1.Pos AS Pos2          /* possession flag one month earlier (NULL if the account was not there) */
INTO    #cs
FROM    #fm f
CROSS JOIN #p p
CROSS APPLY (SELECT CASE WHEN f.AccountStartDate IS NULL OR f.AccountStartDate>f.BatchDate THEN 0
                         ELSE ROUND(CONVERT(FLOAT,(DATEDIFF(DAY,f.AccountStartDate,f.BatchDate)))/365,2) END AS AgeYears) x
LEFT JOIN #hist h1 ON h1.AccountNumber=f.AccountNumber AND h1.MonthOffset=f.MonthOffset+1
WHERE   f.MonthOffset<p.Snapshots;

/* ---- Dur / DurPrev for every snapshot month: Dur = run starting at the snapshot month, DurPrev = run starting one month earlier ---- */
SELECT  c.S, c.AccountNumber
      , COALESCE(MAX(CASE WHEN i.Series='M1P' AND i.Lo<=c.S   AND i.Hi>=c.S   THEN k.CHi-c.S+1 END),0) AS M1PDur
      , COALESCE(MAX(CASE WHEN i.Series='M3P' AND i.Lo<=c.S   AND i.Hi>=c.S   THEN k.CHi-c.S+1 END),0) AS M3PDur
      , COALESCE(MAX(CASE WHEN i.Series='M6P' AND i.Lo<=c.S   AND i.Hi>=c.S   THEN k.CHi-c.S+1 END),0) AS M6PDur
      , COALESCE(MAX(CASE WHEN i.Series='R1P' AND i.Lo<=c.S   AND i.Hi>=c.S   THEN k.CHi-c.S+1 END),0) AS R1PDur
      , COALESCE(MAX(CASE WHEN i.Series='R3P' AND i.Lo<=c.S   AND i.Hi>=c.S   THEN k.CHi-c.S+1 END),0) AS R3PDur
      , COALESCE(MAX(CASE WHEN i.Series='R6P' AND i.Lo<=c.S   AND i.Hi>=c.S   THEN k.CHi-c.S+1 END),0) AS R6PDur
      , COALESCE(MAX(CASE WHEN i.Series='M1P' AND i.Lo<=c.S+1 AND i.Hi>=c.S+1 THEN k.CHi-c.S   END),0) AS M1PDurPrev
      , COALESCE(MAX(CASE WHEN i.Series='M3P' AND i.Lo<=c.S+1 AND i.Hi>=c.S+1 THEN k.CHi-c.S   END),0) AS M3PDurPrev
      , COALESCE(MAX(CASE WHEN i.Series='M6P' AND i.Lo<=c.S+1 AND i.Hi>=c.S+1 THEN k.CHi-c.S   END),0) AS M6PDurPrev
      , COALESCE(MAX(CASE WHEN i.Series='R1P' AND i.Lo<=c.S+1 AND i.Hi>=c.S+1 THEN k.CHi-c.S   END),0) AS R1PDurPrev
      , COALESCE(MAX(CASE WHEN i.Series='R3P' AND i.Lo<=c.S+1 AND i.Hi>=c.S+1 THEN k.CHi-c.S   END),0) AS R3PDurPrev
      , COALESCE(MAX(CASE WHEN i.Series='R6P' AND i.Lo<=c.S+1 AND i.Hi>=c.S+1 THEN k.CHi-c.S   END),0) AS R6PDurPrev
INTO    #dur
FROM    #cs c
CROSS JOIN #p p
LEFT JOIN #isl i ON i.AccountNumber=c.AccountNumber AND i.Lo<=c.S+1 AND i.Hi>=c.S
CROSS APPLY (SELECT CASE WHEN i.Hi>c.S+p.RunWindow-1 THEN c.S+p.RunWindow-1 ELSE i.Hi END AS CHi) k
GROUP BY c.S, c.AccountNumber;

SELECT  c.*
      , d.M1PDur, d.M3PDur, d.M6PDur, d.R1PDur, d.R3PDur, d.R6PDur
      , d.M1PDurPrev, d.M3PDurPrev, d.M6PDurPrev, d.R1PDurPrev, d.R3PDurPrev, d.R6PDurPrev
      , CASE WHEN d.M6PDur>12 AND d.M6PDur<=24 AND c.Repossessed=0 THEN 'LT12M'
             WHEN d.M6PDur>24 AND d.M6PDur<=36 AND c.Repossessed=0 THEN '12_23M'
             WHEN d.M6PDur>36 AND c.Repossessed=0 THEN '24M_Plus' END AS HeldGroup
INTO    #core_h
FROM    #cs c
INNER JOIN #dur d ON d.S=c.S AND d.AccountNumber=c.AccountNumber;

/* ---- movements for the other arrears definitions: 1+/3+/6+ MIA and ATBR, for 3/6/12/24 months, Out / Held / In ---- */
SELECT  c.S
      , v.Series
      , k.K AS Months
      , x.Kind AS Measure
      , COALESCE(SUM(x.Val),0) AS Cases
INTO    #fact_movements
FROM    #core_h c
CROSS APPLY (VALUES ('M1P',c.M1PDur,c.M1PDurPrev),('M3P',c.M3PDur,c.M3PDurPrev),('M6P',c.M6PDur,c.M6PDurPrev)
                  , ('R1P',c.R1PDur,c.R1PDurPrev),('R3P',c.R3PDur,c.R3PDurPrev),('R6P',c.R6PDur,c.R6PDurPrev)) v(Series,Dur,DurPrev)
CROSS JOIN (VALUES (3),(6),(12),(24)) k(K)
CROSS APPLY (VALUES ('In',   CASE WHEN v.Dur=k.K AND c.Repossessed=0 THEN 1 END)
                  , ('Held', CASE WHEN v.Dur>k.K AND c.Repossessed=0 THEN 1 END)
                  , ('Out',  CASE WHEN v.DurPrev>=k.K AND ((v.Dur=0 AND c.Pos2=0) OR c.RepLM=1) THEN -1 END)) x(Kind,Val)
GROUP BY c.S, v.Series, k.K, x.Kind;

/* ---- LTA (12+ months at 6+ MIA / 4.9998% ATBR): Out / Held <=12m / Held 13-24m / Held 25m+ / In, cases and balance.
   Out is -1 per case; its balance is the PRIOR month balance and is shown positive, exactly as the SAS summary. ---- */
SELECT  c.S
      , v.Basis
      , n.Band
      , n.SortOrder
      , COALESCE(SUM(n.Cnt),0) AS Cases
      , COALESCE(SUM(n.Bal),0) AS Balance
INTO    #fact_lta
FROM    #core_h c
CROSS APPLY (VALUES ('MIA',c.M6PDur,c.M6PDurPrev),('ATBR',c.R6PDur,c.R6PDurPrev)) v(Basis,Dur,DurPrev)
CROSS APPLY (VALUES
     ('Out',         1, CASE WHEN v.DurPrev>=12 AND ((v.Dur=0 AND c.Pos2=0) OR c.RepLM=1) THEN -1 END, CASE WHEN v.DurPrev>=12 AND ((v.Dur=0 AND c.Pos2=0) OR c.RepLM=1) THEN c.Bal2 END)
   , ('Held <=12m',  2, CASE WHEN v.Dur>12 AND v.Dur<=24 AND c.Repossessed=0 THEN 1 END,                CASE WHEN v.Dur>12 AND v.Dur<=24 AND c.Repossessed=0 THEN c.Bal1 END)
   , ('Held 13-24m', 3, CASE WHEN v.Dur>24 AND v.Dur<=36 AND c.Repossessed=0 THEN 1 END,                CASE WHEN v.Dur>24 AND v.Dur<=36 AND c.Repossessed=0 THEN c.Bal1 END)
   , ('Held 25m+',   4, CASE WHEN v.Dur>36 AND c.Repossessed=0 THEN 1 END,                              CASE WHEN v.Dur>36 AND c.Repossessed=0 THEN c.Bal1 END)
   , ('In',          5, CASE WHEN v.Dur=12 AND c.Repossessed=0 THEN 1 END,                              CASE WHEN v.Dur=12 AND c.Repossessed=0 THEN c.Bal1 END)) n(Band,SortOrder,Cnt,Bal)
GROUP BY c.S, v.Basis, n.Band, n.SortOrder;

/* ---- aged mortgage book (denominator of the rate lines): accounts >= 3 years old with a balance ---- */
SELECT  c.S, COUNT(*) AS Accounts, SUM(c.Mature) AS MatureAccounts, SUM(c.MatureBal) AS MatureBalance
INTO    #fact_book
FROM    #core_h c
GROUP BY c.S;

/* ---- RAG of the held LTA cases by time held (payment rating from the last 4-7 months of arrears; same rules as the SAS) ---- */
SELECT  q.S, q.AccountNumber, q.HeldGroup
      , MAX(CASE WHEN h.MonthOffset=q.S   THEN h.ArrAmt END) AS Arr1
      , MAX(CASE WHEN h.MonthOffset=q.S+1 THEN h.ArrAmt END) AS Arr2
      , MAX(CASE WHEN h.MonthOffset=q.S+2 THEN h.ArrAmt END) AS Arr3
      , MAX(CASE WHEN h.MonthOffset=q.S+3 THEN h.ArrAmt END) AS Arr4
      , MAX(CASE WHEN h.MonthOffset=q.S+4 THEN h.ArrAmt END) AS Arr5
INTO    #held_arr
FROM    #core_h q
INNER JOIN #hist h ON h.AccountNumber=q.AccountNumber AND h.MonthOffset BETWEEN q.S AND q.S+4
WHERE   q.HeldGroup IS NOT NULL
GROUP BY q.S, q.AccountNumber, q.HeldGroup;

SELECT  a.S, a.HeldGroup, rt.Rating
INTO    #held_rating
FROM    #held_arr a
CROSS APPLY (SELECT COALESCE(a.Arr1,-1) AS A1, COALESCE(a.Arr2,-1) AS A2, COALESCE(a.Arr3,-1) AS A3, COALESCE(a.Arr4,-1) AS A4, COALESCE(a.Arr5,-1) AS A5) c
CROSS APPLY (SELECT (CASE WHEN c.A1>c.A2 THEN 1 ELSE 0 END) AS Det1, (CASE WHEN c.A2>c.A3 THEN 1 ELSE 0 END) AS Det2
                  , (CASE WHEN c.A3>c.A4 THEN 1 ELSE 0 END) AS Det3, (CASE WHEN c.A4>c.A5 THEN 1 ELSE 0 END) AS Det4
                  , (CASE WHEN c.A1<c.A2 THEN 1 ELSE 0 END) AS Imp1, (CASE WHEN c.A2<c.A3 THEN 1 ELSE 0 END) AS Imp2
                  , (CASE WHEN c.A3<c.A4 THEN 1 ELSE 0 END) AS Imp3) f
CROSS APPLY (SELECT CASE WHEN f.Det1=1 OR (f.Det2+f.Det3+f.Det4)>=2 THEN 'Red'
                         WHEN f.Imp1=1 AND f.Imp2=1 AND f.Imp3=1 THEN 'Green'
                         ELSE 'Amber' END AS Rating) rt;

SELECT  r.S, r.HeldGroup, r.Rating, COUNT(*) AS Cases
INTO    #fact_rag
FROM    #held_rating r
GROUP BY r.S, r.HeldGroup, r.Rating;

/* =====================================================================================================
   RESULT SETS FOR POWER BI  (S = months back from LatestMonth; joined to the month table so every row carries its month)
   ===================================================================================================== */
SELECT  m.MonthStart, FORMAT(m.MonthStart,'MMM-yy') AS MonthLabel, m.MonthOffset AS S
FROM    #months m CROSS JOIN #p p WHERE m.MonthOffset<p.Snapshots ORDER BY m.MonthStart;           /* dim_month */

SELECT  m.MonthStart, f.Basis, f.Band, f.SortOrder, f.Cases, f.Balance
FROM    #fact_lta f INNER JOIN #months m ON m.MonthOffset=f.S ORDER BY m.MonthStart, f.Basis, f.SortOrder;   /* fact_lta */

SELECT  m.MonthStart, f.Series
      , CASE LEFT(f.Series,1) WHEN 'M' THEN 'MIA' ELSE 'ATBR' END AS Basis
      , CASE SUBSTRING(f.Series,2,1) WHEN '1' THEN '1+' WHEN '3' THEN '3+' ELSE '6+' END AS Definition
      , f.Months, f.Measure, f.Cases
FROM    #fact_movements f INNER JOIN #months m ON m.MonthOffset=f.S ORDER BY m.MonthStart, f.Series, f.Months, f.Measure;  /* fact_movements */

SELECT  m.MonthStart, b.Accounts, b.MatureAccounts, b.MatureBalance
FROM    #fact_book b INNER JOIN #months m ON m.MonthOffset=b.S ORDER BY m.MonthStart;                /* fact_book */

SELECT  m.MonthStart, r.HeldGroup
      , CASE r.HeldGroup WHEN 'LT12M' THEN 'Held up to 12m' WHEN '12_23M' THEN 'Held 13-24m' ELSE 'Held 25m+' END AS HeldLabel
      , r.Rating, r.Cases
FROM    #fact_rag r INNER JOIN #months m ON m.MonthOffset=r.S ORDER BY m.MonthStart, r.HeldGroup, r.Rating;  /* fact_rag */

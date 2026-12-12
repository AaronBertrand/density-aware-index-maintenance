/* 03-reset-maintenance.sql */

USE IndexDensityLab;
GO

IF DB_NAME() <> N'IndexDensityLab' OR @@TRANCOUNT <> 0
BEGIN;
  THROW 50001, 'Use the dedicated IndexDensityLab database.', 1;
END;

DROP TABLE IF EXISTS
     dbo.IDL_M_None,
     dbo.IDL_M_Stats,
     dbo.IDL_M_Reorganize,
     dbo.IDL_M_RebuildMatch,
     dbo.IDL_M_Rebuild,
     dbo.IDL_M_SparseNone,
     dbo.IDL_M_SparseBuild;

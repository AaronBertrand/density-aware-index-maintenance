/* 03-reset-maintenance.sql */

USE IndexDensityLab;
GO

DROP TABLE IF EXISTS
     dbo.IDL_M_None,
     dbo.IDL_M_Stats,
     dbo.IDL_M_Reorganize,
     dbo.IDL_M_RebuildMatch,
     dbo.IDL_M_Rebuild,
     dbo.IDL_M_SparseNone,
     dbo.IDL_M_SparseBuild;
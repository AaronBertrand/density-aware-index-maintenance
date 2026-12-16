/* 00-create-database.sql */

USE [master];
GO

IF @@TRANCOUNT <> 0 OR (2 & @@OPTIONS) = 2
BEGIN;
  THROW 50000, 'Run this setup in autocommit mode.', 1;
END;

IF DB_ID(N'IndexDensityLab') IS NOT NULL
BEGIN;
  THROW 50000, 'IndexDensityLab already exists.', 1;
END;

BEGIN TRY
  /* Modify file locations and sizes if necessary. */
  EXEC sys.sp_executesql N'
    CREATE DATABASE IndexDensityLab
        ON ([name] = N''IDL_Data'', SIZE = 16384MB,
            FILEGROWTH = 1024MB,
            FILENAME = N''E:\SQLData\IDL.mdf'')
    LOG ON ([name] = N''IDL_Log'', SIZE = 8192MB,
            FILEGROWTH = 64MB,
            FILENAME = N''F:\SQLLog\IDL.ldf'');';

  EXEC sys.sp_executesql N'
    ALTER DATABASE IndexDensityLab
      SET COMPATIBILITY_LEVEL = 170;

    /* No initial full backup: effectively pseudo-simple. */
    ALTER DATABASE IndexDensityLab SET RECOVERY FULL;';
END TRY
BEGIN CATCH
  THROW;
END CATCH;
GO

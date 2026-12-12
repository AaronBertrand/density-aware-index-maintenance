/* 00-create-database.sql */

USE [master];
GO

/* DROP DATABASE IF EXISTS IndexDensityLab; */
GO

/* modify file locations and sizes if necessary */
CREATE DATABASE IndexDensityLab
    ON (name = 'IDL_Data', size = 16384MB, 
        filegrowth = 1024MB, 
        filename = 'E:\SQLData\IDL.mdf')
   LOG ON (name = 'IDL_Log', size = 8192MB, 
        filegrowth = 64MB, 
        filename = 'F:\SQLLog\IDL.ldf');
GO

ALTER DATABASE IndexDensityLab SET COMPATIBILITY_LEVEL = 170;
/* No initial full backup; effectively pseudo-simple recovery. */
ALTER DATABASE IndexDensityLab SET RECOVERY FULL;

USE IndexDensityLab;
GO

# Remove-GIGABYTE-APP

一鍵移除 Windows 上所有 GIGABYTE(技嘉)安裝的軟體。

## 使用方式

1. 下載整個資料夾(ZIP 要先解壓縮,不能在壓縮檔裡直接執行)。
2. 雙擊 `Remove-GIGABYTE.bat`,在 UAC 視窗按「是」。
3. 等它跑完(解除安裝程式跳出的確認視窗會自動點掉),完成後重新開機。

只想先看會移除哪些項目、不做任何變更:

```powershell
powershell -ExecutionPolicy Bypass -File .\Remove-GigabyteApps.ps1 -DryRun
```

## 會做的事

1. 建立系統還原點
2. 移除 GIGABYTE 排程工作
3. 停止並停用 GIGABYTE 服務
4. 結束執行中的 GIGABYTE 程序
5. 移除 GIGABYTE 的 Microsoft Store App
6. 靜默執行每個官方解除安裝程式(自動按掉「Will uninstall / Uninstall Success」等視窗;要求重新開機的視窗會選「稍後」或「否」)
7. 清除殘留的服務、開機啟動項目、資料夾、捷徑與「已安裝的應用程式」登錄項目;使用中刪不掉的檔案會排定在下次開機時刪除
8. 重新掃描一次,列出還有沒有殘留

支援的解除安裝程式:NSIS、Inno Setup、InstallShield、MSI,以及 `.bat` 等其他類型。

**不會移除硬體驅動程式(顯示卡、音效、網路、晶片組等),也不會動到其他廠商的軟體。**

## 移除後又自己裝回來?

技嘉主機板的 BIOS 預設會在開機時把下載程式(`GigabyteUpdateService.exe`)放回 Windows,再次提示安裝。要徹底停用,請進 BIOS 關閉:

`Settings` → `IO Ports` → `Gigabyte Utilities Downloader Configuration`(較舊的主機板稱為 `APP Center Download & Install`)

更新 BIOS 或清除 CMOS 後,這個選項可能會恢復成開啟。

## 參數

| 參數 | 說明 |
| --- | --- |
| `-DryRun` | 只列出會被移除的項目,不做任何變更(不需系統管理員權限) |
| `-PurgeUserData` | 一併刪除 `%APPDATA%` / `%LOCALAPPDATA%` 下的 GIGABYTE、GiMATE 設定資料夾 |
| `-NoRestorePoint` | 不建立系統還原點 |

除了 `-DryRun`,其他參數要在「以系統管理員身分執行」的 PowerShell 裡使用,例如:

```powershell
powershell -ExecutionPolicy Bypass -File .\Remove-GigabyteApps.ps1 -PurgeUserData
```

執行記錄會存成腳本旁的 `Remove-GIGABYTE_<時間>.log`。若結果列出未能移除的項目,重新開機後再執行一次即可。

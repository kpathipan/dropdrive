#!/bin/bash
# Real queue logic, fake downloads: no network, credentials or saved user data.
set -euo pipefail
cd "$(dirname "$0")/.."
OUT=$(mktemp -d)
trap 'rm -rf "$OUT"' EXIT
xcrun swiftc -O -swift-version 5 -enable-bare-slash-regex -default-isolation MainActor \
  DropDrive/ViewModels/DropDriveViewModel.swift \
  DropDrive/Services/{DownloadService,VideoDownloadService,TransferGuard,TempCleaner,DownloadActivityService,FolderSelectionService,BandwidthLimiter}.swift \
  DropDrive/Models/{GoogleAccount,DownloadRequest,DownloadProgress,DriveLinkAnalysis,QueueItem,DownloadHistoryItem,ExternalLinkReceipt,AutomationCommand,UploadJob}.swift \
  DropDrive/Utilities/{BoundedAsyncMap,DestinationCapacity,DownloadQueuePolicy,DuplicateDownloadLocation,FileCategoryClassifier,Formatters,GoogleDriveLinkParser,LinkIdentity,SupportedLinkExtractor,TikTokPlayerMedia,TransferSlots,UniqueDestinationNaming,VideoDownloadPolicy,VideoProcessLifetime}.swift \
  scripts/download-queue-harness/Stubs.swift scripts/download-queue-harness/main.swift \
  -o "$OUT/queue-harness"
"$OUT/queue-harness"

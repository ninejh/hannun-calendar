# Install Hannun Calendar 1.0.0

[한국어](#한국어)

Hannun Calendar 1.0.0 (build 8) runs on Apple silicon Macs (M series) with macOS 14 Sonoma or later.

## Back up before updating

Save your edits and quit Hannun Calendar. Keep a separate copy of your previous app. Use Time Machine or another backup tool to back up `board.json`, which contains your panels’ data, layout and board settings. Include the app’s macOS preferences file if it exists. Use the paths for the app version you’re replacing. If you’ve used both installs, back up both sets of files.

| App you’re replacing | Board file | macOS preferences, if present |
| --- | --- | --- |
| App with the `io.github.ninejh.hannuncalendar` bundle ID, including 1.0.0 | `~/Library/Containers/io.github.ninejh.hannuncalendar/Data/Library/Application Support/HannunCalendar/board.json` | `~/Library/Containers/io.github.ninejh.hannuncalendar/Data/Library/Preferences/io.github.ninejh.hannuncalendar.plist` |
| Older app with the `io.hannun.calendar` bundle ID | `~/Library/Containers/io.hannun.calendar/Data/Library/Application Support/HannunCalendar/board.json` | `~/Library/Containers/io.hannun.calendar/Data/Library/Preferences/io.hannun.calendar.plist` |

Back up important calendar events separately using your calendar service’s backup or export options. Upgrading boards with real user data still needs verification.

## Download and install

1. From the [official v1.0.0 GitHub release](https://github.com/ninejh/hannun-calendar/releases/tag/v1.0.0), download the DMG or ZIP and the matching `SHA256SUMS`. For the DMG, run `shasum -a 256 Hannun-Calendar-arm64.dmg` in the folder containing the download. For the ZIP, run `shasum -a 256 Hannun-Calendar-arm64.zip`. Compare the result with the entry for that file in `SHA256SUMS` before opening it.
2. Open the DMG and drag **Hannun Calendar** to **Applications**. If you downloaded the ZIP, unzip it and move the app to **Applications**. Quit any running copy before replacing it.
3. Open Hannun Calendar from **Applications**. To show the calendars already on your Mac, choose **Connect calendars** and grant full calendar access. You can use local panels without connecting a calendar.

If macOS reports that the file is damaged or contains malware, stop and check the download and the [v1.0.0 release notes](https://github.com/ninejh/hannun-calendar/releases/tag/v1.0.0) while keeping system protections on.

## Update or restore

If you’re using beta.6 or earlier, install 1.0.0 manually to get the updater. On later betas, you can choose **Check for Updates…** in the Hannun Calendar menu. You decide whether to install an available update.

To go back to an older version, quit the app and make a separate backup of your current board and preferences first. Restore the previous app. Before opening it, copy the verified board backup from that version into its board path in the table above, with the filename `board.json`. For an older `io.hannun.calendar` app, use that app’s own container. Restore its matching preferences to the preferences path in the same row if you backed them up. Keep both backups until you’ve opened the restored board and checked your data. Removing the app leaves your local data on the Mac.

## 한국어

한눈 캘린더 1.0.0(빌드 8)은 macOS 14 Sonoma 이상을 사용하는 Apple Silicon Mac(M 시리즈)에서 쓸 수 있어요.

### 업데이트 전에 백업하기

편집 중인 내용을 저장하고 한눈 캘린더를 종료해 주세요. 이전 버전의 앱을 따로 보관해 주세요. Time Machine이나 다른 백업 도구로 패널 데이터, 배치, 보드 설정이 들어 있는 `board.json`을 백업해 주세요. macOS의 앱 환경설정 파일이 있으면 함께 백업해 주세요. 교체할 앱에 해당하는 경로를 사용해 주세요. 두 종류의 앱을 모두 사용했다면 양쪽 파일을 모두 백업해 주세요.

| 교체할 앱 | 보드 파일 | macOS 앱 환경설정 파일(있는 경우) |
| --- | --- | --- |
| 1.0.0 등 번들 ID가 `io.github.ninejh.hannuncalendar`인 앱 | `~/Library/Containers/io.github.ninejh.hannuncalendar/Data/Library/Application Support/HannunCalendar/board.json` | `~/Library/Containers/io.github.ninejh.hannuncalendar/Data/Library/Preferences/io.github.ninejh.hannuncalendar.plist` |
| 번들 ID가 `io.hannun.calendar`인 이전 앱 | `~/Library/Containers/io.hannun.calendar/Data/Library/Application Support/HannunCalendar/board.json` | `~/Library/Containers/io.hannun.calendar/Data/Library/Preferences/io.hannun.calendar.plist` |

중요한 일정은 사용 중인 캘린더 서비스의 백업이나 내보내기 기능으로 따로 보관해 주세요. 실제로 사용하던 보드의 업데이트는 아직 확인이 필요해요.

### 다운로드와 설치

1. [공식 GitHub v1.0.0 릴리스](https://github.com/ninejh/hannun-calendar/releases/tag/v1.0.0)에서 DMG 또는 ZIP과 같은 릴리스의 `SHA256SUMS`를 받아 주세요. 다운로드한 파일이 있는 폴더에서 DMG는 `shasum -a 256 Hannun-Calendar-arm64.dmg`, ZIP은 `shasum -a 256 Hannun-Calendar-arm64.zip`을 실행해 주세요. 파일을 열기 전에 결과를 `SHA256SUMS`의 해당 파일 값과 비교해 주세요.
2. DMG를 열고 **Hannun Calendar**를 **응용 프로그램** 폴더로 옮겨 주세요. ZIP을 받았다면 압축을 푼 뒤 앱을 **응용 프로그램** 폴더로 옮겨 주세요. 기존 앱을 교체하기 전에 실행 중인 앱을 종료해 주세요.
3. **응용 프로그램** 폴더에서 한눈 캘린더를 열어 주세요. Mac에 등록한 캘린더를 보려면 **캘린더 연결하기**를 선택하고 캘린더 전체 접근 권한을 허용해 주세요. 캘린더를 연결하지 않아도 이 Mac에 저장되는 패널을 쓸 수 있어요.

macOS에 파일 손상이나 악성 소프트웨어 경고가 보이면 실행을 멈추고, 시스템 보호 기능을 켠 상태에서 다운로드한 파일과 [v1.0.0 릴리스 노트](https://github.com/ninejh/hannun-calendar/releases/tag/v1.0.0)를 확인해 주세요.

### 업데이트와 복원

beta.6 이하에서는 업데이트 기능이 없어요. 1.0.0을 직접 설치해 주세요. 이후 베타 버전에서는 한눈 캘린더 메뉴에서 **업데이트 확인…**을 선택할 수 있어요. 업데이트 설치 여부는 직접 결정할 수 있어요.

이전 버전으로 돌아가려면 앱을 종료하고 현재 보드와 설정을 먼저 별도로 백업해 주세요. 이전 앱을 복원한 뒤 앱을 열기 전에, 그 버전에서 만든 확인된 보드 백업을 위 표에서 해당하는 경로에 `board.json`이라는 이름으로 복사해 주세요. 번들 ID가 `io.hannun.calendar`인 앱은 그 앱의 컨테이너에 복원해 주세요. 환경설정도 백업해 뒀다면 같은 행에 있는 환경설정 경로에 복원해 주세요. 복원한 보드를 열어 데이터를 확인할 때까지 두 백업을 모두 보관해 주세요. 앱을 지워도 이 Mac에 저장한 데이터는 남아요.

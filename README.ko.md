# 한눈 캘린더

[English](README.md)

한눈 캘린더는 Mac 바탕화면에서 일정과 마감, 프로젝트, 메모를 함께 보는 오픈소스 캘린더 보드예요. 보드의 격자에 달력과 최대 네 개의 패널을 배치할 수 있어요. 보드의 빈 곳을 길게 눌러 배치 편집을 열면 달력과 패널을 옮기고 크기를 조절할 수 있어요. 각 패널 제목의 메뉴에서 표시할 패널을 골라 보세요.

오늘, 중요한 마감, 진행 중인 프로젝트, 빠른 메모, 정기 결제, 할 일, 습관 체크, 세계 시계, 집중 타이머 중에서 고를 수 있어요. 정기 결제에서는 다음 결제일과 월평균 예상액을 볼 수 있어요. 매일 실천할 습관을 등록하거나, 도시를 추가해 그곳의 현재 시각을 확인해 보세요.

## 1.0.0 다운로드

한눈 캘린더 **1.0.0(빌드 8)**은 첫 정식 버전이에요. macOS 14 Sonoma 이상을 사용하는 Apple Silicon Mac(M 시리즈)에서 쓸 수 있어요.

[Mac용 다운로드](https://hannun-calendar.vercel.app/#download) · [설치와 백업 안내](INSTALL.md#한국어)

beta.6 이하에서는 업데이트 기능이 없어요. 1.0.0을 직접 설치해 주세요. 이후 베타 버전에서는 한눈 캘린더 메뉴에서 **업데이트 확인…**을 선택할 수 있어요. 업데이트 설치 여부는 직접 결정할 수 있어요.

실제 캘린더 계정의 연결과 동기화, 실제로 사용하던 보드의 업데이트는 아직 확인이 필요해요. 캘린더와 알림의 자동 검사는 모의 서비스로 진행했어요. 업데이트 전에 보드와 중요한 일정 데이터를 백업해 주세요. 트랙패드 스크롤 문제와 남은 확인 항목은 [v1.0.0 릴리스 노트](https://github.com/ninejh/hannun-calendar/releases/tag/v1.0.0)에서 볼 수 있어요.

## 소스에서 빌드하기

macOS 14 이상을 사용하는 Apple Silicon Mac, Swift 6가 포함된 Xcode 또는 Command Line Tools, Python 3가 필요해요. 이 디렉터리에서 실행해 주세요.

```sh
zsh scripts/check.sh
zsh scripts/build.sh
```

빌드 폴더에 ad hoc 서명된 **Hannun Calendar.app**이 생겨요. 예시 일정으로 둘러보려면 실행 중인 앱을 종료한 뒤 다음 명령을 실행해 주세요.

```sh
open -n 'build/Hannun Calendar.app' --args --demo
```

데모는 예시 일정과 임시 보드, 모의 서비스를 사용해요. [MIT 라이선스](LICENSE) · [Sparkle 라이선스와 고지](Vendor/Sparkle/LICENSE)

## 캘린더와 개인정보

macOS에 추가한 캘린더를 쓰려면 **캘린더 연결하기**를 선택해 주세요. 로그인과 동기화는 macOS가 관리해요. 기존 일정을 보려면 캘린더 전체 접근 권한을 허용해 주세요. 한눈 캘린더에서 일정을 저장하거나 옮기면 원본 일정도 바뀌어요.

메모, 프로젝트, 정기 결제, 배치, 설정은 이 Mac의 암호화되지 않은 파일에 저장돼요. 별도 앱 계정, 앱 서버, 사용 분석 기능은 없어요. 날씨와 환율을 조회할 때는 반올림한 도시 좌표나 통화 코드와 일반적인 연결 정보가 제공업체에 전송돼요. 설정에서 조회를 끌 수 있어요.

날씨 아이콘은 Open-Meteo의 CC BY 4.0 데이터를 요약한 것이에요. 무료 날씨 서비스는 비상업용이에요. [Open-Meteo](https://open-meteo.com/) · [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) · [날씨 서비스 이용 조건](https://open-meteo.com/en/terms)

환율은 Frankfurter가 제공하는 ECB 데이터를 사용해요. [Frankfurter](https://frankfurter.dev/) · [ECB 이용 안내](https://www.ecb.europa.eu/services/using-our-site/disclaimer/html/index.en.html)

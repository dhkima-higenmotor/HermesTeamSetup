# Hermes Agent 팀 배포용 설치 스크립트 (Windows 10/11)

한 번 실행하면 **Scoop → 개발 도구체인 → Hermes Agent → 팀 표준 구성(LLM/이미지/스킬/플러그인) → Hermes Desktop**
순서로 설치하고, 결과를 로그/요약 테이블로 남깁니다. 재실행해도 안전합니다(멱등).
이 폴더는 **git 프로젝트**입니다(변경 이력 = 팀 표준 변경 이력).

## 파일 구성

| 파일 | 역할 |
|---|---|
| `Install-Hermes.bat` | 더블클릭 설치 (기본: standard + Desktop 소스 빌드 + Portal 로그인 + Gateway 등록) |
| `Check-Hermes.bat` | 더블클릭 상태 점검 (**읽기 전용**, 아무것도 변경하지 않음) |
| `Update-Hermes.bat` | 더블클릭 **전체 시스템 업데이트** (winget → scoop → hermes → desktop → 재실행) |
| `Sync-Hermes-Config.bat` | 더블클릭 팀 표준 설정 재적용 (기 설치 PC: 프로바이더·이미지·스킬·가드·플러그인, 업데이트 없음) |
| `Setup-Hermes.ps1` | 실제 엔진 (PowerShell 5.1 이상) |
| `hermes-setup.json` | 설치할 앱 목록·버킷·프로바이더·이미지·플러그인·IeumOffice·업데이트 토글·타임아웃. 팀 실정에 맞게 이 파일만 수정 |
| `plugins/` | 팀 표준 플러그인 번들 (이미지: `image_gen/qwen-local` + 로컬 플러그인: `dsh-subagent`, `delegation/named-agents`, `model-providers/*`) — 배포 대상: `%LOCALAPPDATA%\hermes\plugins\` |
| `skills/` | 팀 표준 Hermes 스킬 번들 (배포 대상: `%LOCALAPPDATA%\hermes\skills\`) |

## git 사용법

이 공유 폴더가 원본 저장소입니다.

```
git clone "\\hmcwfs01\기술연구소$\58-3 기구팀 공유폴더\HermesTeamSetup" HermesTeamSetup
```

- 공유 폴더에서 직접 git 작업할 때, UNC(네트워크) 경로는 git이 "dubious ownership"으로 거절할 수
  있습니다. 이 경우 각 PC에서 1회 예외 등록:
  `git config --global --add safe.directory "%(prefix)///hmcwfs01/기술연구소$/58-3 기구팀 공유폴더/HermesTeamSetup"`
- 줄끝 규칙은 `.gitattributes` 가 관리합니다: `.bat/.ps1/.psm1` = CRLF, `.json/.md/.py/.yaml` = LF.
  PowerShell 5.1 호환을 위해 `Setup-Hermes.ps1` 은 **UTF-8 BOM + CRLF** 를 유지해야 합니다.

## 사용법

### 1) 팀원 PC (가장 간단)
세 파일을 공유 폴더/USB 에 두고 `Install-Hermes.bat` 을 더블클릭합니다.
- 관리자 권한 불필요 (현재 사용자에 설치)
- 진행 중 브라우저 OAuth(Portal 로그인) 창이 열리면 사내 계정으로 로그인

### 2) PowerShell 로 옵션 지정
```powershell
# 계획만 확인 (아무것도 설치하지 않음) - 반드시 먼저 돌려보세요
.\Setup-Hermes.ps1 -DryRun

# 개발자 표준
.\Setup-Hermes.ps1 -SetupProfile standard -Portal -Gateway -Backup

# CAD/SolidWorks 사용자
.\Setup-Hermes.ps1 -SetupProfile cad -Portal -Gateway -Backup -Tweak

# 관리용 최소 구성 (GUI 도구 제외)
.\Setup-Hermes.ps1 -SetupProfile minimal -Desktop none

# 상태 점검 / 전체 시스템 업데이트 / 이미지 구성 / 가드 구성 / 플러그인 구성 / 팀 설정 재적용
.\Setup-Hermes.ps1 -Mode check
.\Setup-Hermes.ps1 -Mode update          # = -Mode systemupdate (전체 시스템 업데이트)
.\Setup-Hermes.ps1 -Mode imagegen        # 이미지 생성/편집 구성만 (재)적용
.\Setup-Hermes.ps1 -Mode guards          # 반복 루프 가드(degeneracy-guard) 구성만 (재)적용
.\Setup-Hermes.ps1 -Mode plugins          # 팀 표준 플러그인(카탈로그 설치 + 로컬 번들 배포 + 활성화)만 (재)적용
.\Setup-Hermes.ps1 -Mode sync            # 기 설치 PC에 팀 표준 설정만 재적용
```

### 3) 무인 설치 (RMM/SCCM 등)
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File \\server\share\Setup-Hermes.ps1 `
  -SetupProfile standard -Desktop source -NonInteractive -Backup
```
`-NonInteractive` 는 대화형 Portal 로그인을 건너뜁니다. 팀 공통 모델/키를 쓸 경우
`hermes-setup.json` 의 `hermesConfigSet` 에 값을 넣거나, 배포 후 각 PC 에서
`hermes setup --portal` 을 1회 실행합니다.

## 설치되는 것

**Scoop 자체 + 버킷** `extras`, `versions`, `nirsoft` (실패해도 경고만 내고 계속 진행)

| 프로파일 | Scoop 앱 |
|---|---|
| core (전원) | `git`, `7zip`, `aria2` |
| minimal | + `ripgrep`, `uv`, `gh` |
| standard | + `jq` `fd` `bat` `delta` `git-lfs` `openssh` `everything` `windows-terminal` `codegraph` `pandoc` `extras/quarto` `extras/vscode` |
| cad | + `extras/freecad`, `imagemagick` |

> `git` 은 Hermes 의 `terminal` 도구가 실제로 사용하는 셸(Git Bash)이므로 항상 먼저 설치합니다.
> `python` 은 Scoop 으로 설치하지 않습니다. 버킷의 python 은 3.15.x 로 Hermes 지원 범위(`>=3.11,<3.15`)를
> 넘기 때문입니다. Hermes 는 자체 고정 Python 3.14 를 쓰고, 사용자 프로젝트는 `uv python install 3.12` 를 사용하세요.

**Hermes Agent** 는 공식 `install.ps1`(-NonInteractive) 로 설치됩니다.
→ `%LOCALAPPDATA%\hermes` 에 런타임(Python 3.14 / Node / ripgrep / FFmpeg / Chromium)까지 자가 완결 설치,
User PATH 등록. 이미 설치돼 있으면 건너뛰고 갱신 단계에서 `hermes update` 합니다.

**팀 표준 이미지 생성/편집 (qwen-local)**
- masta(10.124.1.64:8189)의 ComfyUI qwen-image 서비스 (`qwen-image-2.1-turbo`, OpenAI 호환 `/v1`, 키 불필요)
- 프로젝트의 `plugins/image_gen/qwen-local` 번들이 `%LOCALAPPDATA%\hermes\plugins\` 에 배포되고
  `hermes plugins enable image_gen/qwen-local` 로 활성화됩니다 (멱등, 신규 PC에서도 비대화면).
- `image_gen.provider` / `image_gen.model` / `image_gen.qwen-local.base_url` / `image_gen.qwen-local.model`
  config 기록 + 반영 확인.
- 생성: JSON 4키 `{model,prompt,size,n}` (`/images/generations`), 편집: multipart `/images/edits` + image 파일 파트.

**팀 표준 스킬**
- 프로젝트 `skills/` 이하가 `%LOCALAPPDATA%\hermes\skills\` 에 내용 해시 비교로 멱등 배포됩니다
  (현재: `team-windows-system-update`).

**팀 표준 플러그인 (레퍼런스 PC 수렴)**
- `hermes-setup.json` 의 `plugins` 섹션이 단일 소스이며, 설치/갱신/동기화 흐름 모두에 자동 포함됩니다.
  - `catalog` — 카탈로그 플러그인(`google`, `hermes-lang-ko-plus`, `hermes-mobile-app-connector`,
    `homeassistant`, `hwpx-plugin`, `qqbot`, `weixin`): 미설치 시 `hermes plugins install` 로 설치 후
    `hermes plugins enable` 로 활성화 (상태 게이트 멱등). `google`/`qqbot`/`weixin`/
    `hermes-mobile-app-connector` 는 신규 PC 에서 Hermes 기본 설치일 수 있어 자동으로 SKIP 됩니다.
  - `bundles` — 프로젝트 `plugins/<경로>` 번들(`dsh-subagent`, `delegation/named-agents`,
    `model-providers/antigravity-acp`, `model-providers/opencode-acp`):
    내용 해시 비교로 멱등 배포 후 `<경로>` 형식으로 활성화합니다.
- `degeneracy-guard` 는 `degeneracyGuard` 섹션, `image_gen/qwen-local` 은 `imageGen` 섹션이
  담당하므로 이 목록에 포함하지 않습니다.
- 자격 증명이 필요한 플러그인(`homeassistant` URL/토큰, `qqbot`/`weixin` 봇 키 등)은 자격 증명 없이
  유휴 상태로 설치·활성화만 됩니다. `image_gen/beelink` 는 개인 폴백 게이트웨이(Tailscale)라 팀 표준에서 제외했습니다.
  원치 않는 플러그인은 JSON 에서 해당 줄만 지르면 됩니다.
- 끄기: `plugins.enabled=false`. 수동 확인: `-Mode check` 의 '팀 플러그인 설치/활성화' 행.

**팀 표준 반복 루프 가드 (degeneracy-guard)**
- 소형/양자화 LLM 의 반복(퇴화) 루프 대응: 큐레이션 카탈로그 플러그인 `degeneracy-guard` 를
  `hermes plugins install` (카탈로그 고정 SHA) 후 `hermes plugins enable` 로 활성화합니다 (멱등).
- 스트리밍 반복 감지·인시던트 기록, 퇴화 출력을 안내문으로 대체, 루프 형태의 도구 호출을
  승인 게이트로 보냅니다 (무응답/타임아웃 = 거부, fail-closed).
- `hermes plugins doctor degeneracy-guard` 로 `OK ... 5 hook(s)` 확인.
- 인시던트 기록: `%LOCALAPPDATA%\hermes\plugin-data\degeneracy-guard\incidents\`
- 끄기: `hermes-setup.json` 의 `degeneracyGuard.enabled=false`.

**IeumOffice (GitHub 직접 다운로드 설치 + AI 설정 수렴)**
- 같은 팀 문서 편집 환경 중 하나이므로 함께 자동 설치합니다: `hermes-setup.json` 의 `ieumoffice`
  섹션이 소스. 버전 게이트(latest 조회, 동일 버전이면 SKIP)로 GitHub 릴리스의
  `IeumOffice-Setup-<버전>.exe`(NSIS)를 직접 다운로드해 `/S` 조용한 설치합니다(관리자 권한
  없으면 per-user 기본값 유지). 실행 중이면 종료 후 설치하며, 기존 AI 설정은 보존됩니다.
- AI 설정(`%APPDATA%\IeumOffice\ai-settings.json`)은 Hermes와 동일한 공급원을 사용합니다:
  LLM 은 `provider=custom` + 커스텀 엔드포인트(`ep-hermesteam`)로 위 프로바이더 섹션의
  모델/베이스 URL 을 쓰고, 이미지는 `media.imageProvider=custom` + `media.providers.custom`
  (모델/베이스 URL)으로 imageGen 섹션(qwen-local) 설정을 그대로 적용합니다. 기존 sealed 키는
  건드리지 않고, 키가 없는 항목만 병합하므로 앱을 덮어쓰지 않습니다. 설정은 앱을 재시작하면
  적용됩니다. 끄기: `ieumoffice.enabled=false`. 점검은 `-Mode check` 의 'IeumOffice 설치/AI 설정' 행.

**Hermes Desktop**
- `-Desktop source` : `hermes desktop --build-only` 로 빌드 + 시작메뉴/바탕화면 바로가기 생성
- `-Desktop msix` : 공식 설치 페이지를 열어줌 (Win11 22H2+ 서명 패키지, 자동갱신은 앱 내부)
- `-Desktop none` : 건너뜀

## LLM 프로바이더 자동 구성 (팀 표준: HMCWMASTA)

설치 흐름에 **STEP 8b. 프로바이더/모델 자동 구성** 이 포함되어 있어, 팀원 PC가 모두 같은
게이트웨이·모델을 쓰도록 자동으로 설정합니다. 값은 `hermes-setup.json` 의 `provider` 섹션이
유일한 출처이며, 다른 서버로 바꾸려면 이 섹션만 수정하면 됩니다.

```json
"provider": {
  "enabled": true,
  "name": "hmcwmasta",
  "baseUrl": "http://10.124.1.64:6006/v1",
  "model": "masta_model",
  "apiMode": "chat_completions",
  "apiKey": "",
  "registerCustomProvider": true
}
```

| 대상 | 값 |
|---|---|
| 게이트웨이 | `http://10.124.1.64:6006/v1` (HMCWMASTA, OpenAI 호환) |
| 모델 | `masta_model` (512K 컨텍스트, 텍스트+이미지 입력 — 현재 basalt/amperite 엔진) |
| API 키 | 불필요 (사내망 열림 게이트웨이) — 다른 서버로 바꿀 때만 `apiKey` 채우면 등록 JSON에 포함됩니다 |

이 단계가 하는 일과 안전장치:
1. `/v1/models` 도달성 + 모델 존재 확인 (실패해도 구성은 쓰고 WARN — VPN/사내망에서 재실행하면 반영)
2. `model.base_url` / `model.default` / `model.provider=custom:hmcwmasta` / `model.api_mode` 기록
3. `custom_providers` 에 등록 — **이미 다른 프로바이더가 있으면 절대 덮어쓰지 않고 WARN** 으로 수동 병합을 안내
4. 등록 후 `config get` 으로 **실제 반영을 읽어와 검증** (exit code 만 믿지 않음)
5. `hermes chat` 으로 게이트웨이 경유 실추론 1회 왕복 (`-SkipProviderCheck` 로 생략)

```powershell
.\Setup-Hermes.ps1 -Mode provider          # 프로바이더 구성만 (재)적용 - 기존 PC 재설정에도 사용
.\Setup-Hermes.ps1 -Mode provider -SkipProviderCheck
.\Setup-Hermes.ps1 -Mode provider -HermesProfile testprov   # 격리 프로필에서 테스트(실설정 무영향)
```

## 전체 시스템 업데이트 (`-Mode update` / `Update-Hermes.bat`)

**winget → scoop(본체/버킷/앱) → hermes update → hermes desktop --build-only →
팀 구성 재적용(프로바이더/이미지/스킬/가드/플러그인) → (업데이트 전 실행 중이던 프로그램 재실행)** 순서로 수행합니다.

**지능형 프로세스 처리**
- Scoop 앱: `scoop\apps\<앱>\current\` 경로에서 실행 중인 프로세스를 먼저 우아 종료
  (`CloseMainWindow` → 4초 대기 → 강제 종료)하고 갱신 후 재실행합니다.
  "still running" 오류를 사전에 방지합니다.
- Hermes Desktop(`Hermes.exe`): 갱신/재빌드 전 종료, 완료 후 재실행 (Electron 다중 프로세스는
  실행 파일당 1회 재실행).
- Gateway(`python -m hermes_cli.main --profile default gateway run --quiet` — `hermes_cli.main` 과
  `gateway` 토큰 단어 경계 매칭, 사이에 인자(`--profile` 등)가 껴도 감지; 런처형 `hermes.exe gateway ...`도 감지):
  게이트웨이 정지(`hermes gateway stop`) → 갱신 → 게이트웨이 시작(`hermes gateway start`)(스케줄 작업
  `Hermes_Gateway`) 또는 백그라운드 재실행(`hermes gateway run`).
- winget: 업그레이드 목록의 이름과 일치하는 앱(설치 루트 `%LOCALAPPDATA%\Programs`, `Program Files*`,
  실행 파일 이름 단어 경계 매칭, 3자 이상)을 종료 후 업그레이드 — 휴리스틱이므로 누락/과잉 매칭이
  가능하고, 잔여 실패는 결과 테이블에 보고됩니다.

**자가 종료 가드**
- 스크립트 자신의 조상 프로세스 체인(`Win32_Process.ParentProcessId`)은 **어떤 경우에도 종료하지 않습니다**.
- Hermes 세션(에이전트 터미널/Desktop 대화) 안에서 실행하면 게이트웨이는 건드리지 않고, **`hermes update`
  단계를 건너뛴다**: `hermes update` 는 갱신 전 게이트웨이를 자체 정지하는데, 그 종료 캐스케이드가
  스크립트 프로세스 트리까지 종료시킨다(실측: exit -15, 업데이트 중단). Desktop 재빌드/팀 구성 수렴/
  재실행은 정상 수행된다.
- 완전한 자동 갱신을 원하면 Hermes 세션 밖(외부 터미널, `Update-Hermes.bat` 더블클릭)에서 실행하세요.

**토글** (`hermes-setup.json` > `systemUpdate`): `winget` / `scoop` / `hermes` 세그먼트,
`restartRunning`(재실행queue), `wingetTimeoutSeconds`(기본 3600).
## 기 설치 PC에 팀 설정 반영 (`-Mode sync` / `Sync-Hermes-Config.bat`)

Hermes 를 이미 설치한 PC 에서 **전체 업데이트 없이** 최신 팀 표준 설정만 다시 적용합니다.
`Sync-Hermes-Config.bat` 더블클릭(또는 `-Mode sync`)이 수행하는 일은 전부 다음과 같습니다:

1. 프로바이더/모델 구성 재적용 (게이트웨이 도달성 확인 + `config set` + 반영 검증 + 실추론 1회)
2. 이미지 생성/편집 모델 구성 재적용 (플러그인 번들 배포 + 활성화 + config 기록)
3. 팀 표준 스킬 번들 재배포 (해시 비교 멱등)
4. 반복 루프 가드(degeneracy-guard) 설치/활성화 + doctor/read-back 검증
5. 팀 표준 플러그인 수렴 (카탈로그 설치 + 로컬 번들 배포 + 활성화)
6. IeumOffice 설치/업데이트(GitHub) + AI 설정 병합

제약: winget/scoop/hermes 업데이트, Desktop 재빌드, 프로세스 종료/재실행은 수행하지 않습니다.
이미 반영된 PC 에서는 각 단계가 SKIP 을 보고하고(멱등), 네트워크(GitHub) 차단 시 가드 단계는 WARN 만 냅니다.
수동 실행: `.\Setup-Hermes.ps1 -Mode sync [-DryRun]`

## 반복 루프 가드 (`-Mode guards`)

소형/양자화 모델이 같은 문장을 무한 반복하는 퇴화(degeneracy) 루프에 대한 안전장치입니다.
`hermes-setup.json` > `degeneracyGuard` 가 단일 소스이며, 설치 및 `-Mode update` 흐름에 자동 포함됩니다.

| 항목 | 값 | 설명 |
|---|---|---|
| `enabled` | `true` | `false` 면 이 단계 전체를 건너뜀 |
| `plugin` | `degeneracy-guard` | 카탈로그 플러그인 이름 |
| `allowTools` | `""` | 쉼표 구분 도구명 (예: `terminal,execute_code`) — 설정 시 사용자 환경변수 `DEGENERACY_GUARD_ALLOW_TOOLS` 로 기록, 게이트웨이 재시작 후 적용 |

- 동작 순서: (1) `hermes plugins install degeneracy-guard` (미설치 시) → (2) `hermes plugins enable degeneracy-guard`
  → (3) `hermes plugins doctor` + `config get plugins.enabled` 읽기 백으로 검증.
- 네트워크(GitHub) 차단 시: WARN 으로 남고 나머지 설치를 계속합니다. 네트워크가 되는 곳에서
  재실행하면 수렴합니다.
- 수동 확인: `hermes plugins doctor degeneracy-guard` → `OK ... 5 hook(s)`,
  `hermes plugins list` 에서 `degeneracy-guard enabled` 확인.

## SolidWorks

Scoop 에는 SolidWorks 매니페스트가 **없습니다**(검증 완료). 본체는 Dassault 공식 설치 관리자로 설치하며,
스크립트는 설치 여부만 감지해 보고합니다. 연동은 세 가지 중 선택:
1. **COM 직접 제어** (권장, 추가 설치물 없음) — Hermes 런타임의 pywin32 로 `SldWorks.Application` 연결
2. **MCP 서버** — `-SwMcpRepo <git-url>` 지정 시 clone + `uv sync` 까지 수행 (등록 명령은 안내 출력)
3. **매크로 생성/실행** — `.bas`/VBA 기반 배치

## 확인해야 할 경고

| 경고 | 의미/조치 |
|---|---|
| `개발자 모드 OFF` | Scoop 의 junction 생성 실패 시 "Manifest removed" 오진 발생. 설정 → 개발자 설정 → 켜기 |
| `LongPaths OFF` | `-Tweak` 로 활성화 (관리자 필요 시 명령 안내 출력) |
| `22621 미만` | Desktop MSIX 사용 불가. `-Desktop source` 는 정상 |
| `bash 미발견` | `scoop install git` 후 새 터미널에서 재실행 |

## 고장 진단

- 로그: `%LOCALAPPDATA%\HermesTeamSetup\logs\<모드>-<타임스탬프>.log` (UTF-8 — 콘솔 cp949 대신 로그를 읽으세요)
- Hermes 설치 실패: `%LOCALAPPDATA%\hermes\logs\install.log`
- `scoop install` 이 한 앱에서 몇 분째 무응답 → aria2 정지. 스크립트가 900초에 강제 종료하고 FAIL 로 기록합니다.
  재실행하면 해당 앱부터 이어 설치됩니다.
- Scoop 앱 갱신이 "still running" 으로 막히면 그 앱(또는 자동시작 항목)이 실행 중이라는 뜻입니다.
  전체 업데이트 루틴은 이 프로세스를 먼저 종료하므로 `-Mode update` 를 사용하세요.
- winget 패키지 업그레이드 실패: 시스템 와이드 설치본은 관리자 권한이 필요할 수 있습니다.
  해당 패키지만 관리자로 재실행하세요.
- Desktop 이 낡은 UI 를 보면: `hermes desktop --build-only` (또는 `-Mode update` —
  `hermes update` 는 Desktop 을 재빌드하지 않습니다).

## 참고 (중요)

Hermes Agent 는 Scoop/pip/brew 로 배포되지 않으며 공식 지원 대상도 아닙니다.
이 스크립트는 그 제약을 전제로 "도구체인은 Scoop, Hermes 는 공식 설치 스크립트" 로 계층을 분리한 구성입니다.
업데이트 책임도 동일하게 분리됩니다 — winget/scoop 앱은 각 PackageManager 가, Hermes 는 `hermes update` 가,
Desktop 셸은 `hermes desktop --build-only` 가 담당합니다. 전체 흐름은 `-Mode update` 하나가 캡슐화합니다.

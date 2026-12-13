# Hermes Agent 팀 배포용 설치 스크립트 (Windows 10/11)

한 번 실행하면 **Scoop → 개발 도구체인 → Hermes Agent → Hermes Desktop** 순서로 설치하고,
결과를 로그/요약 테이블로 남깁니다. 재실행해도 안전합니다(멱등).

## 파일 구성

| 파일 | 역할 |
|---|---|
| `Install-Hermes.bat` | 더블클릭 설치 (기본: standard + Desktop 소스 빌드 + Portal 로그인 + Gateway 등록) |
| `Check-Hermes.bat` | 더블클릭 상태 점검 (**읽기 전용**, 아무것도 변경하지 않음) |
| `Update-Hermes.bat` | 더블클릭 갱신 (scoop → hermes → desktop 순서 보장) |
| `Setup-Hermes.ps1` | 실제 엔진 (PowerShell 5.1 이상) |
| `hermes-setup.json` | 설치할 앱 목록·버킷·타임아웃. 팀 실정에 맞게 이 파일만 수정 |

## 사용법

### 1) 팀원 PC (가장 간단)
세 파일을 공유 폴더/USB 에 두고 `Install-Hermes.bat` 을 더블클릭합니다.
- 관리자 권한 불필요 (현재 사용자에 설치)
- 진행 중 브라우저 OAuth( Portal 로그인) 창이 열리면 사내 계정으로 로그인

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

# 상태 점검 / 갱신
.\Setup-Hermes.ps1 -Mode check
.\Setup-Hermes.ps1 -Mode update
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
  "model": "qwen3.8-flash-next-iq3_s",
  "apiMode": "chat_completions",
  "apiKey": "",
  "registerCustomProvider": true
}
```

| 대상 | 값 |
|---|---|
| 게이트웨이 | `http://10.124.1.64:6006/v1` (HMCWMASTA / Strata, OpenAI 호환) |
| 모델 | `qwen3.8-flash-next-iq3_s` (262K 컨텍스트, 텍스트+이미지 입력) |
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

- 로그: `%LOCALAPPDATA%\HermesTeamSetup\logs\setup-<모드>-<타임스탬프>.log`
- Hermes 설치 실패: `%LOCALAPPDATA%\hermes\logs\install.log`
- `scoop install` 이 한 앱에서 몇 분째 무응답 → aria2 정지. 스크립트가 900초에 강제 종료하고 FAIL 로 기록합니다.
  재실행하면 해당 앱부터 이어 설치됩니다.
- Scoop 앱 갱신이 "still running" 으로 막히면 그 앱(또는 자동시작 항목)이 실행 중이라는 뜻입니다. 종료 후 재실행.
- Desktop 이 낡은 UI 를 보면: `hermes desktop --build-only` (또는 `-Mode update`)

## 참고 (중요)

Hermes Agent 는 Scoop/pip/brew 로 배포되지 않으며 공식 지원 대상도 아닙니다.
이 스크립트는 그 제약을 전제로 "도구체인은 Scoop, Hermes 는 공식 설치 스크립트" 로 계층을 분리한 구성입니다.
업데이트 책임도 동일하게 분리됩니다 — Scoop 앱은 `scoop update`, Hermes 는 `hermes update`.

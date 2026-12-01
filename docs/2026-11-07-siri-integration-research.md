# Siri 연동 방법 조사

볼륨 믹서의 기능(앱별 음량, 시스템 볼륨, 입출력 장치, 유리 종류)을 Siri로 쓰는 방법을 조사한 결과입니다. 2026년 11월 7일, macOS 27.2 기준이며, 구현하지 않고 조사만 했습니다.

## 요약

- macOS 27.2 정식 버전의 Siri AI는 서드파티 앱의 사용자 정의 동작을 실행하지 않는 것으로 보입니다. 서드파티 동작을 Siri AI에 넣는 기능은 27.3 베타의 개발자 프리뷰로 시작됐고, 개발용으로 서명한 빌드에서만 동작합니다.
- 볼륨 믹서에 맞는 공식 경로는 개발자 프리뷰의 도구 인텐트(tool intent)입니다. 기존 동작을 Siri가 부를 수 있는 도구로 표시하는 방식이라, 볼륨이나 장치처럼 정해진 분류(스키마)에 없는 동작도 다룰 수 있습니다.
- 지금 바로 쓰려면 단축어 앱의 '셸 스크립트 실행' 동작으로 볼륨 믹서에 명령을 보내고, Siri에서 그 단축어를 이름으로 부르는 방법이 현실적입니다. 다만 볼륨 믹서에 터미널 명령을 따로 추가해야 합니다.

## 이번에 시험한 것

App Intents 동작 10개와 Siri 문구 7개를 넣어 시험했고, 지금은 모두 삭제했습니다.

| 단계 | 결과 |
|---|---|
| macOS 26에서 동작 등록 | 단축어 실행기가 볼륨 믹서 동작을 불러온 기록이 있음 |
| macOS 27.2, 임시 서명 | 팀 ID가 없어 시스템이 앱 신원을 만들지 못하고 등록 실패 |
| 개발 인증서로 서명 | 앱 프로세스 등록 성공 |
| 동작 정보 변경 후 다시 색인 | 시스템이 새 내용으로 다시 색인 |
| Siri와 Spotlight에서 실행 | 실행기가 동작 0개로 시작해 4분 뒤 시간 초과, 앱에는 요청이 오지 않음 |

시험할 때는 업데이트 뒤 시스템의 동작 목록에서 빠진 것이 원인이라고 추정했습니다. 조사해 보니 더 근본적인 이유가 있습니다. 27.2에서는 서드파티 동작을 Siri AI가 쓰는 기능 자체가 일반 빌드에 열려 있지 않습니다.

## Siri AI의 구조

### 스키마

Apple 문서는 Siri AI가 앱의 동작을 '스키마(schema)'로 이해한다고 설명합니다. 스키마는 메일, 사진, 메시지처럼 영역(domain)별로 묶여 있고, 스키마를 따르면 앱의 동작이 Apple Intelligence가 요청을 처리할 때 쓰는 '앱 도구 상자(app toolbox)'에 들어갑니다.

- Siri와 Apple Intelligence에서 쓰이는 주요 영역은 오디오, 캘린더, 카메라, 시계, 메일, 지도, 메시지, 메모, 전화, 사진, 미리 알림, 검색, 비디오입니다.
- 오디오 영역의 스키마 7개는 재생, 보관함 추가, 재생 목록 추가, 스테이션 만들기, 주변 음악 인식, 좋아요 표시, 재생 대기열 준비뿐입니다. 볼륨, 음소거, 출력이나 입력 장치 선택은 없습니다.
- 그래서 볼륨 믹서의 기능은 어떤 스키마에도 맞지 않습니다.

### 도구 인텐트(개발자 프리뷰)

스키마에 없는 동작은 Siri AI 개발자 프리뷰의 도구 인텐트로 넣습니다.

- Apple 문서는 Siri가 "앱이 App Intents로 명시적으로 내놓은" 사용자 정의 동작만 찾고 실행할 수 있다고 설명합니다.
- `@AppIntent(AppIntentTraits)` 매크로나 `ToolIntent` 프로토콜로 기존 동작을 Siri가 부를 수 있는 도구로 만듭니다.
- 여러 동작을 묶는 '앱 스킬(App Skills)', 결과를 보여 주는 카드(`CardSnippet`), Xcode의 Siri 연동 검사 도구도 함께 나왔습니다.

개발자 프리뷰의 조건은 다음과 같습니다.

| 항목 | 내용 |
|---|---|
| 시작 | 2026년 11월 3일, iOS와 macOS 27.3 첫 베타(보도 기준) |
| 플랫폼 | iOS, iPadOS, macOS, visionOS. Apple Intelligence를 지원하는 기기 |
| 지역 | Apple Intelligence와 Siri AI를 제공하는 지역 |
| 빌드 | Xcode로 빌드하고 개발용 프로파일(development profile)로 서명 |
| 배포 | 내부 TestFlight만 가능. 외부 테스터와 App Store 배포판에서는 동작하지 않음 |
| 안정성 | 프리뷰 동안 API와 Siri 동작이 바뀔 수 있음 |
| 정식 제공 | Apple 문서에 시기 없음. 보도에 따라 몇 달 뒤, 또는 2027년 봄 App Store 제출 |
| 언어 | 언어 목록이 없어 한국어 지원 여부를 확인하지 못함 |

### App Shortcuts 문구

이번에 넣었던 방식이 App Shortcuts 문구입니다. Apple의 Siri AI 문서는 이 방식을 다루지 않습니다. 개발자 포럼에는 문구에 앱 이름을 넣으면 비교적 잘 맞는다는 보고와, 스키마 밖의 동작은 Siri가 직접 실행하지 않는다는 보고가 함께 있습니다.

## 방법 비교

| 방법 | 지금 가능 여부 | 장점 | 한계 |
|---|---|---|---|
| 도구 인텐트 | 27.3 베타 설치 시 | 자연어로 바로 실행, 공식 경로 | 프리뷰 기간에는 개발 빌드만, API 변경 가능, 한국어 미확인 |
| 오디오 스키마 | 해당 없음 | 없음 | 볼륨과 장치 동작이 없음 |
| App Shortcuts 문구 | 27.2에서 실패 | 이미 만들어 본 코드가 있음 | 27.3 이후 다시 시험해야 함 |
| 단축어와 셸 스크립트 | 가능(추정) | 지금 macOS에서 쓸 수 있음 | 터미널 명령 추가 필요, 정해진 이름으로만 부름 |
| 음성 제어 사용자 명령 | 가능(추정) | Siri 없이 말로 단축어 실행 | Siri가 아님, 명령을 직접 만들어야 함 |
| Siri 모델 위임 | 불가 | Siri가 Claude로 MCP 도구를 쓸 수 있음 | 비공개 권한이 필요하고, 실험 프로젝트는 SIP와 AMFI를 꺼야 함 |

### 단축어와 셸 스크립트

Siri는 단축어 앱에 있는 단축어를 이름으로 실행할 수 있습니다. 볼륨 믹서에 터미널 명령을 추가하면 단축어의 '셸 스크립트 실행' 동작으로 그 명령을 부를 수 있습니다.

1. MCP 서버 실행 파일에 명령줄 방식을 추가합니다. 예: `volume-mixer-mcp call set_app_volume '{"app":"Spotify","volume":30}'`
2. 단축어 앱에서 그 명령을 실행하는 단축어를 만들고 '회의 모드'처럼 부르기 쉬운 이름을 붙입니다.
3. Siri에게 그 이름을 말하면 실행됩니다.

- **장점:** 앱 신원이나 Siri AI 프리뷰와 관계없이 동작하고, 앱 쪽 변경은 작습니다.
- **한계:** 자유로운 문장은 이해하지 못하고 단축어 이름으로만 부를 수 있습니다. 음량처럼 바뀌는 값은 단축어가 따로 묻거나, 값마다 단축어를 만들어야 합니다. macOS 27에서 이 조합을 음성으로 실행한 사례는 찾지 못했습니다.

### 음성 제어 사용자 명령

손쉬운 사용의 음성 제어(Voice Control)에서 사용자 명령을 만들어 단축어를 실행할 수 있습니다. 시스템 설정 > 손쉬운 사용 > 음성 제어에서 명령을 추가하고, 실행할 동작으로 '단축어 실행'을 고릅니다. Siri는 아니지만 말로 볼륨 믹서 단축어를 부를 수 있습니다.

### Siri 모델 위임

macOS 27 코드에서 Siri가 쓰는 모델을 외부 모델로 바꾸는 기능이 발견됐다는 보도가 있습니다. 이 기능은 Apple의 비공개 권한(`com.apple.developer.model-delegation`)이 필요하고 서드파티에 열리지 않았습니다. 이 기능으로 Claude를 Siri에 연결한 실험 프로젝트가 있지만, SIP와 AMFI를 꺼야 해서 권하지 않습니다.

## 추천 순서

1. **당장 Siri로 쓰고 싶을 때:** 볼륨 믹서에 터미널 명령을 추가하고, 자주 쓰는 조절을 단축어로 만들어 Siri로 이름을 불러 씁니다.
2. **macOS 27.3이 나오거나 베타를 설치할 때:** 서명을 개발 인증서로 바꾸고, 삭제한 App Intents 코드를 바탕으로 도구 인텐트를 붙여 시험합니다. 실행 코드는 MCP와 같은 것을 쓰면 됩니다.
3. **정식 제공 뒤:** App Store 배포판에서도 동작하는지, 한국어로 동작하는지 확인합니다.

## 지금 상태

- **Siri 연동 코드:** App Intents 동작, Siri 문구, 이를 위한 실행 코드와 테스트를 모두 삭제했습니다. 설치된 앱에도 동작 정보가 없습니다.
- **서명:** Siri 시험을 위해 바꿨던 개발 인증서(Apple Development) 서명도 원래의 임시 서명(ad-hoc)으로 되돌렸습니다. macOS 27에서는 임시 서명 앱의 동작이 시스템에 등록되지 않으므로, 다시 시험하려면 서명을 개발 인증서로 바꿔야 합니다. 이번 시험에서는 `Config/Signing.xcconfig`에 `CODE_SIGN_STYLE = Manual`, `CODE_SIGN_IDENTITY = Apple Development`와 팀 ID를 지정했고, `scripts/build-dmg.sh`가 앱을 다시 서명할 때도 같은 인증서를 쓰게 했습니다.
- **인증서:** 시험 때 만든 개발 인증서와 중간 인증서(Worldwide Developer Relations G3)는 로그인 키체인에 그대로 있습니다.
- **확인 필요:** 개발자 프리뷰가 요구하는 '개발용 프로파일'이 macOS에서 프로비저닝 프로파일까지 뜻하는지는 확인하지 못했습니다. 이번 시험에서는 프로파일 없이 인증서로만 서명했습니다.

## 참고 자료

- [Apple: App schema domains](https://developer.apple.com/documentation/appintents/app-schema-domains)
- [Apple: Audio 영역 스키마](https://developer.apple.com/documentation/appintents/app-schema-domain-audio)
- [Apple: Making actions and content discoverable by Apple Intelligence](https://developer.apple.com/documentation/appintents/making-actions-and-content-discoverable-by-apple-intelligence)
- [Apple: Apple Intelligence and Siri AI](https://developer.apple.com/documentation/appintents/apple-intelligence-and-siri-ai)
- [Apple: Siri AI Developer Preview](https://developer.apple.com/documentation/appintents/siri-ai-developer-preview)
- [WWDC26: Build intelligent Siri experiences with App Schemas](https://developer.apple.com/videos/play/wwdc2026/240/)
- [eWeek: Apple Opens Siri AI to App Developers](https://www.eweek.com/news/apple-siri-ai-developer-preview/)
- [Beebom: iOS 27.3 Beta Finally Gives Siri AI Third-Party App Support](https://gadgets.beebom.com/news/ios-27-3-developer-beta-siri-ai-third-party-app-support)
- [Apple 개발자 포럼: App Intents](https://developer.apple.com/forums/topics/machine-learning-and-ai/machine-learning-and-ai-app-intents)
- [Apple: Siri로 단축어 실행하기](https://support.apple.com/guide/shortcuts-mac/apd07c25bb38/mac)
- [Apple: Mac에서 음성 제어 사용자화하기](https://support.apple.com/guide/mac-help/mchl9899c8a5)
- [MacRumors: Siri AI를 ChatGPT, Claude로 바꿀 수 있다는 코드 분석](https://www.macrumors.com/2026/09/14/siri-can-be-swapped-out-for-chatgpt-claude/)
- [GitHub: claude-siri-ai(실험 프로젝트)](https://github.com/mpociot/claude-siri-ai/wiki)

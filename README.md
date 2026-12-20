# IIIANCLI

> 구형 iOS용 [Claude](https://claude.ai) · Claude Code 앱

## 출처

- 기반: [mgefimov/claude-legacy-ios](https://github.com/mgefimov/claude-legacy-ios) (Claude Legacy) 1.0.12
- 원 제작자의 오픈소스 명시
- 소스·IPA 재배포: 원 제작자 메일 허락
- 원본 구조·아이디어: 원 제작자 소유

## 주요 변경 사항

- **Claude Code 진입 렉 개선:** iOS 17 미만의 화면 전환 멈춤 해결. 입력창 준비 약 19~33초 → 약 4.5초 (iPhone 14 Pro, iOS 16.1.2)
- **변환 캐시:** 앱 내부 모듈 변환 및 캐시. 두 번째 실행부터 빠른 로드
- **최초 진입 개선:** 숨겨진 웹뷰(JIT)를 통한 변환 가속. 기기 전체 진입 시간 측정 전
- **iOS 16.1 대응:** 웹 프로세스 크래시, "소프트웨어가 오래되었습니다" 안내 페이지, 입력창 위 검은 막대, 사고 라벨·모델 버튼 흰 막대 수정
- **알림:** 백그라운드 상태에서 답변 완료 시 알림. 미검증
- **변환기 자동 업데이트:** 실행 시 GitHub `remote/`의 새 변환기 확인. 서명 검증 후 적용, 적용 과정 상단 진행 배너 표시. claude.ai 화면이 안 뜨면 즉시 재확인, 지원 변환기 부재 시 앱 내 알림

## 구현 방식 변경 (0.0.10)

- **사고 라벨 흰 막대:** "생각 중"·"웹 검색하는 중" 라벨의 반짝임 효과(투명 글자 + 글자 모양으로 오린 `color-mix()` 그라데이션)가 원인. iOS 16.2 미만은 `color-mix()` 미지원, 라벨 전환 중 마스크에서 오리기 누락 → 상자 전체에 밝은 배경. `color-mix()` 미지원 기기에서 해당 규칙을 단색 글자로 대체. 라벨이 안 보이던 문제도 함께 해결
- **모델 버튼 흰 막대:** 실행 직후 claude.ai가 서버 화면용 스타일(`#copies`, `#parts-copies`, `#box-copies`)을 새 스타일 적용 전에 끄는 것이 원인. 약 0.3초간 스타일 없는 화면, 버튼은 브라우저 기본 흰색. 해당 스타일 끄기를 1.5초 지연
- **검증 (iPhone 14 Pro, iOS 16.1.2):** 앱 재실행 + 질문 15회, 앱 재실행 + 모델 변경 20회. 0.1초 간격 화면 검사에서 흰 막대 0회 (수정 전 각각 1회차, 3회차에 발생)

## 구현 방식 변경 (0.0.6~0.0.8)

- **claude.ai 모듈 구조 변경 대응 (2026-12-15):** 새 링커(`$lk$`)의 `import "./x.js"` 의존성 로드, 내보내기 없는 모듈(`export{}`)의 완료 처리
- **변환기 업데이트:** 실행 시 GitHub `remote/transpiler.json` 확인 → ECDSA P-256 서명 검증 → 더 높은 리비전만 적용. 앱 재설치 불필요
- **실행 확인:** 페이지 로드 후 React 앱의 `#root` 연결 여부로 판단 (서버 HTML의 "로딩 중..." 화면과 구분). 미연결 시 GitHub 재확인 → 새 변환기 자동 적용, 없으면 "아직 지원하지 않는 claude.ai 버전" 알림
- **업데이트 진행 표시 (0.0.8):** 새 변환기 다운로드·적용 동안 화면 상단 진행 배너. 다운로드 바이트, 다시 불러온 모듈 수 기준. 배너 표시 중 앱 연결 1초 간격 확인, 확인 시 "적용 완료"
- **검증 (iPhone 14 Pro, iOS 16.1.2):** 고장 변환기 상태에서 GitHub 변환기 자동 적용 후 약 3초 내 정상 화면 복구. 지원 변환기 부재 시 알림 표시 확인

## 설치

1. [GitHub Actions](https://github.com/iiian-V/IIIAN_CL/actions)의 최신 `IIIANCLI` 아티팩트 다운로드
2. [TrollStore](https://github.com/opa334/TrollStore) 또는 사이드로딩([AltStore](https://altstore.io), [Sideloadly](https://sideloadly.io) 등)으로 설치

※ 최초 실행 시 모듈 변환으로 인한 지연. 이후 캐시 사용

## 빌드

- `main` 푸시 시 GitHub Actions에서 서명되지 않은 IPA 생성
- 빌드마다 버전 자동 증가
- macOS: `./build.sh`
- 변환기 배포: `python tools/publish-transpiler.py` → `ClaudeLegacy/legacy-transpiler.js`, `remote/` 커밋 후 `main` 푸시. 앱 재설치 불필요
- 서명 키: 저장소 밖 보관 (`~/.iiiancli/transpiler-signing-key.pem`). 분실 시 기존 앱에 새 변환기 배포 불가

## 호환성

| 기기 | iOS | 상태 |
|------|-----|------|
| iPhone 14 Pro | 16.1.2 | ✅ 확인 (0.0.8) |
| iPhone 13 | 15.5 | ✅ 확인 (원본 프로젝트) |
| iPad 7 | 13.5.1 | ⚠️ UI 문제, 다소 느림 (원본 프로젝트) |

## 사용한 프로젝트

- [claude-legacy-ios](https://github.com/mgefimov/claude-legacy-ios): 원본 앱
- [legacy-transpiler](https://github.com/mgefimov/legacy-transpiler): 자바스크립트 문법 변환기
- [Polyfills](https://github.com/PoomSmart/Polyfills): 자바스크립트 API 폴리필

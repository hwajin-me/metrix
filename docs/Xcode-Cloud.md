# Metrix iOS · Xcode Cloud

## 원격 등록

- Xcode에서 `Metrix.xcodeproj`를 열고 공유 스킴 `Metrix iOS`와 제품 `us.myong.metrix`를 선택한다.
- Product → Xcode Cloud → Create Workflow에서 기존 등록 여부를 확인한다. 처음 등록할 때는 Apple 개발 팀을 확인하고 GitHub에서 `hwajin-me/metrix` 저장소 접근을 승인한다.
- 첫 워크플로 권장값은 `main` 변경 시 iOS Archive, Release, TestFlight Internal Testing Only다. 자동 외부 배포와 스토어 제출은 포함하지 않는다. 테스트 그룹은 배포 대상이 정해진 후 선택한다.
- 첫 실행 전 App Store Connect에서 현재 업로드된 빌드를 확인하고, Cloud의 다음 빌드 번호를 로컬 예약 번호 및 업로드된 번호보다 크게 설정한다. 로컬 빌드와 Cloud가 같은 번호로 업로드하지 않게 한다.
- macOS는 별도 스킴 `Metrix`에서 테스트한다. Mac 배포는 `scripts/release.sh`에서 관리하는 단일 정수 번호를 사용한다. Cloud의 iOS용 `CI_BUILD_NUMBER`로 Mac을 배포하지 않는다. 다음 번호는 `scripts/release.sh mac --numbers`로 확인한다.

## 체크아웃 검증

`ci_scripts/ci_post_clone.sh`는 팀 ID로 Git에서 제외된 서명 설정을 생성한다. 기존 설정이 있으면 유지한다. Cloud에서만 임시 체크아웃의 Debug 및 Release에 `VERSION`과 `CI_BUILD_NUMBER`를 반영한다. 원격 빌드는 커밋된 파일만 사용한다. 로컬 `Secrets.xcconfig`를 커밋하지 않는다.

[Apple 최초 워크플로 등록](https://developer.apple.com/documentation/xcode/configuring-your-first-xcode-cloud-workflow/) · [빌드 환경 변수](https://developer.apple.com/documentation/xcode/environment-variable-reference)

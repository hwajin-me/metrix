# 일반 푸시 라우팅 검토 · 2026-12-23

agy 5회와 별도 코드 대조 결과다. 검토 중 다른 작업에서 토큰 교체 처리와 iOS 활동 만료 시간을 변경했다. 아래 결과는 90초 만료를 적용한 시점 기준이다. 앱 코드는 수정하지 않았다.

## 우선 확인할 문제

1. **iOS를 백그라운드로 보낸 뒤 90초부터 양쪽 알림이 허용된다.** [활동 만료와 우선 판정](Metrix/Models/NotificationRouting.swift#L34)은 상대 기기와 로컬 기기 모두에 같은 만료 조건을 건다. [알림 확장](iOS/MetrixNotifications/NotificationService.swift#L175)은 저장된 세션을 사용한다. Mac이 계속 활동 중이어도 iPhone의 이전 기록이 만료되면 iPhone이 조용히 처리하지 않는다. iOS 우선 시간 2~5분도 새 기록 없이 유지되지 않는다. Mac에서 다른 기기의 수신 가능성을 판단하는 조건과, 실제 푸시를 받은 iOS가 최신 Mac 기록을 판단하는 조건을 분리할 필요가 있다. 단순히 만료 시간을 늘리면 제거된 기기가 Mac 알림을 막는 시간도 늘어난다.
2. **개별 메시지의 수신 가능 여부가 Mac 판단에서 빠진다.** [Mac 처리](Metrix/MetrixMacApp.swift#L392)는 계정만 확인한다. [기기 준비 판정](iOS/Metrix/PushRegistration.swift#L68)은 다른 방의 성공 기록으로도 참이 될 수 있다. 방 A에서 정상 수신한 뒤 방 B에 iOS 기기 전용 백그라운드 정책을 적용하면 Mac이 B의 알림까지 생략할 위험이 있다. 전역 차단은 유지하고 기기별 제한을 따로 검증해야 한다. [iOS 앱 내 처리](iOS/Metrix/PushRegistration.swift#L80)도 기본·기기·방·스페이스 규칙만 검사하므로 Bridge별 차단과 전경 동작의 일치 여부를 확인해야 한다. 이 항목은 정적 분석 결과다.
3. **원격 기기 제거와 활동 취소가 즉시 연결되지 않는다.** [세션 삭제 성공](Metrix/Views/Settings/SettingsSessionsTab.swift#L183) 시 목록을 새로 고친다. 활동 기록의 임의 설치 ID로 삭제한 Matrix 기기를 직접 찾지는 못한다. 새 발행이 없다면 마지막 기록은 iOS 90초, Mac 35초까지 유효하다. 삭제 직후와 만료 직후를 각각 점검해야 한다.

## 5회 검토 내역

| 회차 | 범위 | 대조 결과 |
| --- | --- | --- |
| 1 | 등록·토큰 교체·로그아웃 | 기본 등록은 켜져 있다. [MatrixService](RelayKit/Services/MatrixService.swift#L710)에서 새 등록 성공 후 이전 토큰을 정리하며 로그아웃 시 삭제를 시도한다. 같은 실행 중 정리 누락이라는 초기 지적은 제외했다. 이전 토큰 목록은 메모리에만 있어 재시작을 사이에 둔 교체는 서버 정리까지 확인해야 한다. |
| 2 | 유휴·활동 | 백그라운드 전환 시 기존 활동 시각을 넘기는 구현과 함수 인자가 현재 일치한다. iOS 활동은 앱 전경 상태 기준이다. 화면을 켜 둔 채 입력이 없어도 갱신된다. |
| 3 | iCloud·Bonjour | [설정 동기화](Metrix/Features/SettingsSync.swift#L62)는 모드와 시간을 동기화한다. [활동 발행](Metrix/Features/NotificationPriority.swift#L46)은 별도로 iCloud에 기록한다. 설정 동기화를 꺼도 우선 모드가 켜져 있으면 활동 기록은 계속된다. [Bonjour](Metrix/Features/NearbyDevices.swift#L720)는 주변 기기 기능이 켜진 동일 계정 연결에서만 전송한다. 두 경로의 기록은 설치별로 합치며 충돌하면 양쪽 알림을 허용한다. |
| 4 | 네이티브 설정 | [푸시 끄기](Metrix/Features/PushServerSection.swift#L27) 실패 시에도 등록 재시도가 표시된다. 실제로는 해제 재시도일 수 있어 문구를 구분해야 한다. [Bridge 기본값 변경](Metrix/Features/BridgeNotificationDefaults.swift#L78)과 [재시도](Metrix/Views/Settings/SettingsGeneralTab.swift#L271)는 오프라인에서도 온라인으로 처리한다. 연결 복구 전에는 대기 상태가 적합하다. |
| 5 | 일반 푸시·중복 | 아래의 실제 Swift 함수 실행에서 90초 경계 문제를 재현했다. 양쪽 모두 허용은 중복 가능성을 뜻하며 실제 배너 두 건을 관측한 것은 아니다. |

## 재현 조건

현재 소스의 `Session.quiet(records:now:)`에 동일 계정, 다른 설치 ID, 유효한 등록, 현재 활동 중인 Mac, Mac 유휴 60초, iOS 우선 300초를 넣었다. iOS 마지막 발행과 활동은 같은 시각이다. 모드 4개와 경과 시간 0·89·90·91·180·299초를 조합한 24건에서 양쪽이 동시에 조용해진 경우는 없었다.

| 알림 허용 기기 | 89초 | 90초 | 180초 |
| --- | --- | --- | --- |
| Mac 유휴 전까지 Mac | Mac | 양쪽 | 양쪽 |
| 최근 iOS 활동 우선 | iOS | 양쪽 | 양쪽 |
| 최근 iOS 활동 또는 Mac 유휴 | iOS | 양쪽 | 양쪽 |
| 항상 양쪽 | 양쪽 | 양쪽 | 양쪽 |

서명된 실기기 APNs, 실제 iCloud 전파 지연, Bonjour 연결 단절, 서버 기기 삭제, 화면 조작은 이번 검토에서 실행하지 않았다. UI는 SwiftUI 소스 기준이다.

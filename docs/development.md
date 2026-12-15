# Phát triển NahtV0Mixer

Ứng dụng dùng SwiftPM, AppKit và Core Audio Process Taps công khai. Menu gắn trực tiếp vào `NSStatusItem.menu`; các hàng âm lượng dùng `NSSlider` gốc, không dùng popover hay cửa sổ SwiftUI. Âm thanh không cần driver riêng. App chính dùng Sparkle 2.11.0 cho việc cập nhật. Mục tiêu tối thiểu là macOS 14.4.

## Build và ký mã

```sh
swift test --disable-keychain --disable-netrc
./scripts/build-app.sh --native
./scripts/build-app.sh --universal
```

Build mặc định nằm ở `build/NahtV0Mixer.app`. Chỉ chạy một lệnh build tại một thời điểm. Hai biến môi trường được hỗ trợ:

- `NAHTV0MIXER_APP_OUTPUT`: đường dẫn `.app` đầu ra khác.
- `NAHTV0MIXER_SIGN_IDENTITY`: identity của `codesign`; mặc định `-` (ad-hoc).

Hai đường build dùng cùng artwork đã duyệt trong `Resources/NahtV0Mixer.icon`. SwiftPM gọi `actool`, chép `Assets.car` và ICNS fallback rồi hợp nhất metadata do compiler sinh vào Info.plist. Target Xcode đưa `.icon` vào Resources và chọn `ASSETCATALOG_COMPILER_APPICON_NAME=NahtV0Mixer`, để Xcode thực hiện cùng quy trình trước khi ký. `scripts/make-icon.swift` chỉ tạo template menu bar; không tạo ICNS riêng hoặc bọc thêm nền cho Dock.

Build loại debug map chứa đường dẫn cục bộ rồi ký app. Script từ chối thay thế bundle đang chạy và không khởi chạy ứng dụng. Ad-hoc signing không tương đương Developer ID hoặc notarization; macOS có thể yêu cầu cấp quyền lại sau khi binary thay đổi. Không tự xoá quarantine, sửa TCC hoặc dùng private API để né hộp thoại quyền.

## Kiểm thử

Giữ các lớp bằng chứng tách biệt:

1. `swift test`: logic gom ứng dụng, trạng thái, gain/DSP và vòng đời route với dữ liệu xác định.
2. Build release: Swift/C, metadata bundle, minimum macOS, architectures và chữ ký.
3. Fixture âm thanh cục bộ: tạo nguồn tín hiệu biết trước, kiểm tra âm lượng và dữ liệu đầu ra khi người dùng đã cho phép chạy mixer.
4. Thử trên thiết bị thật: âm thanh nghe được, không phát đôi/mất tiếng, đổi thiết bị, app thoát, sleep/wake và khôi phục sau lỗi.

Bắt đầu bằng loa tích hợp ở chế độ stereo. Chỉ báo tương thích Bluetooth, HDMI, thiết bị đa kênh, máy Intel hoặc độ trễ khi đã kiểm tra trực tiếp. Unit test không chứng minh quyền âm thanh đã được cấp hay audio đang phát ra loa.

Lần cài mới chỉ đọc danh sách thiết bị/ứng dụng. Những lần mở sau khôi phục lựa chọn bật/tắt đã lưu; thay đổi per-app đầu tiên có thể khiến macOS yêu cầu quyền ghi âm thanh hệ thống. Trạng thái quyền chưa xác định phải được xử lý như chưa biết, không tự suy ra đã được cấp. Nếu bị từ chối, người dùng kiểm tra **System Settings → Privacy & Security → Screen & System Audio Recording** (tên mục có thể khác theo phiên bản macOS).

## Đóng gói và cài cục bộ

### WidgetKit

`NahtV0Mixer.xcodeproj` có hai target: app `vip.melab.nahtsoft.mixer` và extension `vip.melab.nahtsoft.mixer.widget`. Project dùng các thư viện của package hiện tại; Xcode thực hiện bước trích xuất App Intents metadata và nhúng extension vào `Contents/PlugIns`.

Chép `config/WidgetSigning.example.xcconfig` thành `WidgetSigning.local.xcconfig`, điền Team thật và dùng chứng chỉ Apple Development. File local bị Git bỏ qua. `./scripts/build-widget-app.sh --native` tạo bản có widget ở `build/widget/NahtV0Mixer.app`; `--unsigned` chỉ kiểm tra biên dịch/cấu trúc ở `build/widget-unsigned`, không chứng minh quyền App Group hoặc widget chạy được. Không ghi Team cá nhân hay chứng chỉ vào source.

App Group macOS có dạng `TEAM_ID.vip.melab.nahtsoft.mixer`. App chính ghi snapshot và xử lý từng lệnh trong nhóm này; extension không import Core Audio và không tạo tap. Lệnh chứa UUID, session và hạn dùng 10 giây; lệnh cũ sau khi app khởi động lại hoặc app đích ngừng phát bị từ chối. Intent tính thao tác toggle/preset từ snapshot mới nhất rồi gửi giá trị cụ thể. Mỗi lệnh có phản hồi và không thực thi lại khi đã có receipt. Heartbeat làm mới dữ liệu trên đĩa mỗi 30 giây, nhưng không yêu cầu WidgetKit reload chỉ vì heartbeat. Reload do thay đổi trạng thái được giới hạn; thao tác do người dùng yêu cầu cập nhật sau khi có kết quả.

Khi đổi bundle ID, app chuyển các thiết lập đã biết từ domain cũ: ngôn ngữ, giao diện, mức âm lượng từng app và lựa chọn bật/tắt mixer. Lease và kênh mở lại của bản cũ được giữ để ngăn hai phiên Mixer cùng sở hữu audio. Quyền macOS và đăng ký đăng nhập thuộc bundle ID, không được sao chép hay sửa ngầm.

```sh
# Bản phát hành có widget, ký bằng identity đã cấu hình:
./scripts/build-widget-app.sh --universal
./scripts/package-release.sh --widget --universal

# Chỉ khi muốn cài và đã thoát ứng dụng:
NAHTV0MIXER_APP_OUTPUT="$PWD/build/widget/NahtV0Mixer.app" ./scripts/install-local.sh
```

`--widget` bắt buộc extension đi kèm; packager kiểm tra phiên bản, kiến trúc, App Group và chữ ký của cả app/extension. Bản thử nghiệm 0.2.1 dùng Apple Development, không có provisioning profile và chưa notarized. Máy khác có thể cần xác nhận Gatekeeper; chưa kiểm tra trên Mac khác. Phát hành Developer ID/notarized là quy trình riêng, cần chứng chỉ tương ứng. Không ký ad-hoc lại extension có App Group của một Team.

Gói ZIP và manifest SHA-256 nằm trong `dist/`. Script đối chiếu version/build với `Resources/Info.plist`, xác minh bundle ID, executable, kiến trúc, minimum macOS, đường dẫn cục bộ và chữ ký. Icon phải có cả `CFBundleIconName`, `CFBundleIconFile`, `Assets.car`, ICNS fallback và template menu bar. Sau đóng gói, nó giải nén vào thư mục tạm và kiểm tra lại app. Bản universal chứa cả arm64 và x86_64; điều đó không chứng minh đã chạy thử trên Intel.

Cài đặt dùng `/Applications/NahtV0Mixer.app` và từ chối khi bản nguồn hoặc đích đang chạy. Script không thoát app, không mở app và không đổi cài đặt đăng nhập. Bật khởi động cùng macOS, nếu được hỗ trợ trong UI, luôn là lựa chọn chủ động của người dùng.

## GitHub và tài liệu

Repository đã được công khai theo yêu cầu của chủ dự án. Push source không đồng nghĩa với phát hành. Khi được yêu cầu release, cập nhật version/build cùng nhau, kiểm thử và tạo gói đã kiểm tra trước khi tải lên; kiểm tra lại bản tải về cùng checksum sau khi phát hành.

Các bản ghi kiểm thử phải nêu rõ môi trường và phạm vi, không lưu âm thanh hay nội dung riêng của người dùng. README/release notes chỉ chứa thông tin cần cho sử dụng; ghi nguồn học hỏi trong `CREDITS.md` cùng commit liên quan. Không chép code từ các nguồn tham khảo.

## Kiểm tra đã thực hiện (2026-10-18)

- Discovery `--diagnose` đọc thiết bị và ứng dụng từ HAL, không tạo tap. Kiểm tra trên macOS 27.0.1, Apple Silicon, loa MacBook Pro 48 kHz.
- Fixture `build/NahtV0Mixer.app/Contents/MacOS/NahtV0Mixer --audio-check` chỉ chạy khi được yêu cầu rõ ràng. Nó tạo WAV tiếng sine nhỏ, chạy tiến trình `afplay` riêng, định vị đúng PID đó, kiểm tra gain/mute rồi giải phóng route và kết thúc tiến trình mẫu. Không thay đổi âm lượng tổng hoặc đầu ra mặc định.
- Kết quả fixture: input/unity peak `0.0198103`; gain 25% output peak `0.00495864`; mute peak `0`; `91136` frame đã xử lý. Đầu ra mặc định không đổi. Đây là phép đo buffer trong callback thực của HAL, không phải bản thu loopback vật lý hoặc phép đo độ trễ.
- Loa máy báo duy nhất một stream tap bắt đầu ở kênh HAL 7 dù callback chỉ có một buffer stereo. Chỉ trường hợp đã xác minh không có hardware input, một tap/stream và format khớp hoàn toàn mới được chuẩn hóa về kênh callback 1. Duplex vẫn kiểm tra nghiêm ngặt.
- UI mở ở trạng thái mixer tắt, đọc đúng thiết bị/âm lượng hiện tại. Mute/volume từng ứng dụng, Bluetooth, HDMI, conferencing và Intel hardware vẫn cần các ca tương thích riêng; không suy ra hỗ trợ mọi thiết bị từ fixture loa máy.

## Kiểm tra bản 0.2.0 (2026-10-22)

- 87 test SwiftPM đạt, gồm migration thiết lập, chờ kết quả route trước phản hồi widget và thao tác toggle/preset trên snapshot mới.
- Build Universal qua shared scheme `NahtV0MixerWidgetApp`; scheme có tên riêng để tránh chọn nhầm executable SwiftPM. Gói `--widget --universal` kiểm tra cả app lẫn extension, metadata 0.2.0/build 3, chữ ký, App Group và đường dẫn build; giải nén ZIP rồi kiểm tra lại.
- Fixture âm thanh thực trên loa MacBook Pro: unity/input peak `0.01983456`, gain 25% peak `0.00495864`, mute peak `0`, 86.016 frame được xử lý; đầu ra mặc định không đổi. Chỉ dùng tiến trình afplay và tín hiệu được tạo cho phép thử.
- Qua hàng đợi lệnh thật của widget đến app đang chạy, nguồn afplay riêng nhận được mute/unmute hai vòng và volume 25%/50%/100%, phản hồi sau khi hết busy và không có lỗi route. Đây là kiểm tra IPC và xử lý lệnh thực; chưa chứng minh thao tác bấm trên giao diện WidgetKit vì công cụ UI không truy cập được ứng dụng menu bar/widget trong lượt kiểm tra này.

## Kiểm tra bản 0.2.1 (2026-10-25)

- Sửa riêng quy trình đóng gói icon, giữ nguyên artwork đã duyệt và logic âm thanh/widget.
- Build SwiftPM native và Xcode Universal có widget đều tạo catalog icon, ICNS fallback và metadata tương ứng trước khi ký. Catalog được đọc lại bằng `assetutil`; chữ ký và tài nguyên icon đều đạt kiểm tra, không chứa đường dẫn máy phát triển.
- Gói Universal 0.2.1/build 4 được giải nén và xác minh lại metadata, kiến trúc, minimum macOS 14.4, App Group, entitlements, chữ ký Apple Development của host/extension và SHA-256.
- Không chạy lại ca âm thanh hoặc thay thế app đang chạy trong phép kiểm tra đóng gói icon này; không suy ra kết quả runtime mới từ build thành công.

- Preview lớn trong Finder đã được kiểm tra trực tiếp trên bundle Universal 0.2.1: icon chữ N–loa dùng toàn bộ nền xanh, không có tấm nền xám bao ngoài. Bản cài đang chạy được giữ nguyên trong khi kiểm tra.

## Ký bản cập nhật

Chạy `scripts/build-widget-app.sh --universal` rồi `scripts/package-release.sh --universal --widget` để đóng gói bản công khai. Dùng `NAHTSOFT_RELEASE_IDENTITY` hoặc cấu hình Git cục bộ `nahtsoft.releaseIdentity` để ký công cụ phát hành. Khoá Ed25519 giữ nguyên mục Keychain của bản trước. Tệp cập nhật đã ký dùng mã định danh mới. Đặt NAHTV0MIXER_RELEASE_DIR để tạo gói và appcast trong thư mục riêng. Giữ nguyên khoá xác minh trong `scripts/sparkle.pub` và Info.plist qua các phiên bản.

Đăng ZIP, SHA-256 và `appcast.xml` đã ký trong cùng GitHub Release có tag trùng `v<phiên bản>`. Dùng `swift scripts/verify-update.swift scripts/sparkle.pub dist/appcast.xml dist/<tên ZIP>` để kiểm tra hai tệp tải về. Không đăng gói SwiftPM thiếu widget lên kênh của ứng dụng đầy đủ.

## Đồng bộ nguồn âm thanh với NahtHub

NahtV0Mixer 0.2.5 ghi nguyên tử danh sách mã đối tượng tiến trình Core Audio vào ForwardExclusions.json trong thư mục Application Support riêng (0700, tệp 0600). Dữ liệu chỉ gồm pid của mixer, cờ enabled và mảng excluded. Sau mỗi thay đổi, thông báo Darwin vip.melab.nahtsoft.mixer.forwardExclusions yêu cầu bên đọc tải lại. Không trao đổi tên, tùy chọn riêng hay mẫu âm thanh.

Khi thêm nguồn, công bố trước khi tạo tap. Khi bỏ nguồn, giữ mã cũ tới khi đã dừng route. Nếu khởi tạo route thất bại, vẫn loại nguồn gốc để tránh lọt âm thanh đã mute. Thay đổi gain trên cùng tập nguồn không ghi lại tệp. Khi mixer tắt, công bố danh sách trống. NahtHub dùng PID của phiên đang chạy để từ chối dữ liệu cũ.


## Chuyển mã định danh từ bản công khai 0.2.3 sang 0.2.5 (build 8)

- Trước khi giao diện và mixer đọc thiết lập, ưu tiên các giá trị đã lưu trong vip.melab.nahtsoft.mixer. Chỉ nhập các tùy chọn còn thiếu và hợp lệ từ vn.levie.NahtV0Mixer, sau đó mới xét com.levie.NahtV0Mixer nếu bản cũ chưa từng chuyển. Giữ dấu mốc migratedMixerPreferences024 của build 7 để tránh khôi phục lại mục đã xóa. Chỉ nhập ngôn ngữ, giao diện, mức âm lượng theo ứng dụng, trạng thái bật mixer và tùy chọn tự kiểm tra cập nhật. Kiểm tra lại quyền thu âm thanh hệ thống và mục mở khi đăng nhập trong macOS.
- Giữ nguyên loại widget và liên kết mở menu. App tạo lại trạng thái trong App Group mới. Lệnh, phản hồi và phiên của widget cũ không được chuyển. Nếu macOS không tự chuyển widget đã ghim, thêm lại widget.
- Sparkle 2.11.0 yêu cầu nguồn cấp có chữ ký và mã ứng dụng khớp. Tắt cập nhật bằng gói .pkg. Nếu cập nhật trong ứng dụng không thành công, có thể thay bản cũ bằng ZIP, không cần chạy lệnh chuyển thiết lập.

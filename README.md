# HyStream — Live Torrent Streaming cho iOS (Rust + SwiftUI + MobileVLCKit)

**HyStream** là ứng dụng xem video trực tiếp từ **link magnet** trên iOS tương tự Stremio, nhưng **không cần cài đặt addon, tài khoản hay server ngoài**. Toàn bộ BitTorrent engine chạy cục bộ ngay trên iPhone/iPad bằng **Rust** (`librqbit`), kết hợp local HTTP Range Server (`axum`) và trình phát **MobileVLCKit**.

## Tính năng chính

- **Dán magnet & xem ngay**: Hỗ trợ nút *Dán & Xem ngay* từ clipboard, nhập tay link `magnet:?xt=...` hoặc mã infohash 40 ký tự.
- **Bắt link `magnet://` trực tiếp**: Bấm link magnet trên Safari/Telegram sẽ mở thẳng **HyStream** và bắt đầu stream.
- **Phát mượt mọi định dạng torrent**: `MobileVLCKit` hỗ trợ `.mkv`, `.mp4`, `.avi`, `.webm`, giải mã phần cứng VideoToolbox, tua nhanh (HTTP `206 Partial Content`), chọn track âm thanh & phụ đề nhúng (SRT/ASS/PGS).
- **Chọn tập phim bộ**: Tự bỏ qua file `sample`, cho phép chọn nhanh tập khi mở torrent nhiều file.
- **Tự dọn cache tạm**: Lưu tạm trong `Library/Caches/hystream-torrents` (loại trừ sao lưu iCloud) và tự động xóa khi đóng trình phát.
- **Tối ưu cho `zsign`**: Cả `HyStreamCore.xcframework` và `MobileVLCKit.xcframework` đều liên kết tĩnh (static), không có dylib lồng nhau.

---

## Cấu trúc dự án

```text
HyStream/
├── Cargo.toml                         # Rust workspace
├── rust/
│   ├── core/                          # hystream-core: librqbit + axum HTTP Range server
│   ├── ffi/                           # hystream-ffi: UniFFI Swift bindings + bindgen CLI
│   └── cli/                           # hystream-cli: CLI test live stream trên Linux/Windows
├── ios/
│   ├── project.yml                    # XcodeGen spec cho HyStream.xcodeproj
│   └── HyStream/                      # SwiftUI App + MobileVLCKit Player + Info.plist
├── scripts/
│   ├── fetch-vlckit.sh                # Tải MobileVLCKit.xcframework chính thức từ VideoLAN
│   └── build-ios-xcframework.sh       # Build Rust aarch64-apple-ios -> HyStreamCore.xcframework
└── .github/workflows/build-ipa.yml    # GitHub Actions tự động build HyStream-unsigned.ipa
```

---

## Cách build file `.ipa` KHÔNG CẦN máy Mac (qua GitHub Actions) & cài bằng `zsign`

### Bước 1: Đẩy mã nguồn lên GitHub
1. Tạo một repository mới trên GitHub (public hoặc private).
2. Đẩy toàn bộ thư mục `HyStream` lên nhánh `main`:
   ```bash
   git init
   git add .
   git commit -m "Initial HyStream MVP"
   git branch -M main
   git remote add origin https://github.com/<username>/HyStream.git
   git push -u origin main
   ```

### Bước 2: Tải `HyStream-unsigned.ipa`
1. Mở tab **Actions** trên GitHub repository của bạn.
2. Chọn workflow **Build HyStream Unsigned IPA** (tự động chạy khi push lên `main`, hoặc bấm **Run workflow**).
3. Chờ hoàn tất (~5–8 phút lần đầu, các lần sau nhanh hơn nhờ cache Cargo + VLCKit).
4. Tải artifact **`HyStream-unsigned-ipa`** và giải nén để lấy `HyStream-unsigned.ipa`.

### Bước 3: Ký `.ipa` bằng `zsign` và cài lên iPhone
Ký bằng chứng chỉ `.p12` và `.mobileprovision` của bạn:

```bash
zsign -k cert.p12 -p "MAT_KHAU_P12" -m profile.mobileprovision \
      -b com.yourname.hystream \
      -n "HyStream" \
      -o HyStream-signed.ipa \
      HyStream-unsigned.ipa
```

*(Nếu dùng `zsign` trên Windows/Linux/Android/iOS như ESign, Scarlet, Feather, GBox, KSign... chỉ cần nhập trực tiếp file `HyStream-unsigned.ipa` và ký cài bình thường.)*

---

## Kiểm thử nhanh Rust Core trên Linux/Windows (không cần iPhone)

Bạn có thể chạy thử engine BitTorrent + HTTP Range Server ngay trên máy tính:

```bash
cargo test -p hystream-core
cargo run -p hystream-cli -- "magnet:?xt=urn:btih:..."
```

CLI sẽ in ra URL dạng `http://127.0.0.1:<port>/stream/0/0/movie.mkv?token=...` — bạn chỉ cần mở URL đó bằng **VLC** hoặc **mpv** để kiểm tra phát & tua ngay lập tức.

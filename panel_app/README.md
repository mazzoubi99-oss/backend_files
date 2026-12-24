# لوحة تحكم المتاجر (Flutter Web)

واجهة ثانية لنفس سيرفر اللوحة `backend_files/panel/main_panel.py`.

البناء، من داخل `panel_app`:

    flutter build web --release --base-href /app/ --no-web-resources-cdn --no-wasm-dry-run

بعدها انسخ محتوى `build/web` على السيرفر داخل `panel/web`، وافتح `http://SERVER:9603/app/`.
المجلد بينقرأ مباشرة، وأول مرة بس بتحتاج تعيد تشغيل `main_panel.py`.

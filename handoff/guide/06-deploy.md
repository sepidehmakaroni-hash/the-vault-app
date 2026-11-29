# ۶. انتشار روی دامنهٔ واقعی

## ۱. دامنه
- **خرید دامنه:** یک دامنهٔ `.ir` از nic.ir (مثلاً `thevault.ir`) و در صورت امکان `.com` هم‌نام. **مالک دامنه، باشگاه باشد.**
- **زیردامنه‌های پیشنهادی:**

  | زیردامنه | کاربرد |
  |---|---|
  | `app.thevault.ir` | اپ اعضا (PWA) |
  | `api.thevault.ir` | API |
  | `admin.thevault.ir` | پنل کارکنان، که فقط از شبکهٔ باشگاه یا با VPN باز شود |
  | `staging.thevault.ir` | نسخهٔ آزمایشی برای دیدن مشتری قبل از انتشار |

## ۲. سرور
- **محل سرور:** داخل ایران، به دلیل درگاه پرداخت، سرعت و قانون «اطلاعات اعضا روی سرور خود باشگاه».
- **کنترل سرور:** سرور اختصاصی یا مجازی‌ای باشد که **باشگاه کنترلش را دارد**. رمز root و دسترسی کامل دست مالک باشد.
- **حداقل مشخصات برای شروع:**
  - ۴ هستهٔ پردازنده؛
  - ۸ گیگ رم؛
  - ۱۶۰ گیگ SSD؛
  - Ubuntu 24.04 LTS.
- **فایل‌های ثابت اپ:** `02-app/` (عکس، فونت، JS، CSS) می‌توانند روی CDN داخلی باشند. **API و دیتابیس روی CDN نروند.**

## ۳. چیدمان روی سرور (پیشنهاد با Docker Compose)
```yaml
services:
  db:     { image: postgres:16, volumes: [pgdata:/var/lib/postgresql/data], env_file: .env }
  redis:  { image: redis:7 }
  api:    { build: ./api, env_file: .env, depends_on: [db, redis] }
  worker: { build: ./api, command: worker, env_file: .env, depends_on: [db, redis] }   # پیامک، یادآوری، کارهای زمان‌بندی‌شده
  nginx:  { image: nginx:stable, ports: ["80:80", "443:443"], volumes: [./nginx:/etc/nginx/conf.d, ./app:/srv/app, ./certs:/etc/ssl/vault] }
volumes: { pgdata: {} }
```

## ۴. Nginx (نمونه)
```nginx
server {
  listen 443 ssl http2;
  server_name app.thevault.ir;
  ssl_certificate     /etc/ssl/vault/fullchain.pem;
  ssl_certificate_key /etc/ssl/vault/privkey.pem;
  add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
  add_header X-Content-Type-Options nosniff always;
  add_header Referrer-Policy strict-origin-when-cross-origin always;
  add_header Content-Security-Policy "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; font-src 'self'; connect-src 'self' https://api.thevault.ir; frame-ancestors 'none'" always;
  root /srv/app;
  location / { try_files $uri /index.html; }
  location ~* \.(webp|woff2|png|svg)$ { expires 30d; add_header Cache-Control "public, immutable"; }
  location ~* \.(js|css)$ { expires 7d; }
  location = /manifest.webmanifest { default_type application/manifest+json; }
}
server { listen 80; server_name app.thevault.ir; return 301 https://$host$request_uri; }
```
- **SSL:** گواهی SSL با Let's Encrypt (`certbot`) یا گواهی ارائه‌دهندهٔ CDN گرفته شود. **PWA بدون HTTPS نصب نمی‌شود.**
- **CORS:** اگر API روی زیردامنهٔ جداست، CORS فقط برای `https://app.thevault.ir` و با `credentials` باز شود. cookie با `Domain=.thevault.ir` تنظیم شود.

## ۵. PWA و نصب روی گوشی
- **manifest و آیکون‌ها:** `manifest.webmanifest` و آیکون‌ها (از جمله نسخهٔ maskable) آماده‌اند. رنگ زمینه و رنگ تم `#1B1C1E` است.
- **Service worker:** نسخهٔ v3 هنوز service worker ندارد. باید اضافه شود:
  - برای فایل‌های ثابت، cache-first با نام کش نسخه‌دار (هش build).
  - برای `/v1/*`، network-only؛ **دادهٔ شخصی کش نشود.**
  - پیام «نسخهٔ تازه آماده است» با دکمهٔ «بارگذاری» نمایش داده شود.
- **نصب در آیفون:** Safari ← اشتراک‌گذاری ← «Add to Home Screen». این اصلی‌ترین راه برای کاربر ایرانی آیفون است.
- **نصب در اندروید:** Chrome ← «Install app». در صورت نیاز، با TWA یا Capacitor نسخهٔ نصبی برای کافه‌بازار و مایکت ساخته شود.
- **به‌روزرسانی:** در `index.html` هر بار عدد `?v=` بالا برود، یا از build با هش نام فایل استفاده شود.

## ۶. پشتیبان‌گیری و نگهداری
- **پشتیبان دیتابیس:** `pg_dump` هر شب، رمزنگاری‌شده. یک نسخه روی دیسک دیگر و یک نسخه بیرون از سرور (در اختیار باشگاه) نگه داشته شود. **بازگردانی پشتیبان هر ماه یک بار آزمایش شود.**
- **پایش:** خطاهای سمت کاربر و سرور ثبت شوند (Sentry خودمیزبان یا GlitchTip). در دسترس بودن سایت هم پایش شود.
- **به‌روزرسانی سیستم:** به‌روزرسانی‌های امنیتی سیستم‌عامل هر ماه نصب شوند.
- **دو محیط:** staging برای دیدن مشتری و production. هیچ تغییری مستقیم روی production نرود.

## ۷. تحویل کد
- **مخزن کد:** کد کامل (اپ، API، پنل) در **مخزن گیت‌هاب یا گیت‌لب خود باشگاه** باشد.
- **فایل README:** شامل نحوهٔ اجرا، متغیرهای محیطی (بدون مقدار واقعی) و نحوهٔ انتشار.
- **مستندات API:** فایل `openapi.yaml` همیشه با API واقعی یکی بماند.

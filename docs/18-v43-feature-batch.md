# دفعة v4.3 — 12 ميزة جديدة + حل لغز تعطيل الإقلاع

> **التاريخ:** 2026-12-28 | **الكيرنال:** 6.12.122 | **الفيرموير:** 51,200 بايت — **51 أمر WMI** (31 رسمي + 20 مخصص)
> النتيجة النهائية: **53 PASS / 0 FAIL** في الجناح الكامل.
> هذه الوثيقة تسجل الدفعة كاملة، والمشاكل التي ظهرت أثناء النشر، ومنهجية تشخيصها، وكيف أُصلحت كل واحدة.

## الميزات الـ 12

| # | الميزة | الواجهة | تنفيذها | الكوميت |
|---|---|---|---|---|
| 1 | **Module params** — استعادة قيم الـ knobs بعد كل reload (`ack_timeout=`, `baw=`, `rc_profile=`, `txpower=`...) | `modprobe ath9k_htc ...` | درايفَر فقط | `8ac3282` |
| 2 | **`status`** — ملف debugfs موحّد يجمع صحة الكارت (wmi_diag + link + آخر blackbox strike + حرارة) | `status` | درايفَر فقط | `13bb034` |
| 3 | **`debugfs-export.sh`** — تصدير دوري للـ knobs إلى CSV/JSON (للـ soak tests وGrafana لاحقاً) | `scripts/` | سكربت فقط | `7d762af` |
| 4 | **`profile`** — presets جاهزة: `longrange` / `noisy` / `clear` تضبط مجموعة knobs بضربة واحدة | `profile` | درايفَر (debugfs) | `1adf330` |
| 5 | **`airtime`** — عيّنات CCA/airtime busy لكل قناة (% إشغال) | `airtime` | درايفَر فقط | `4a094ad` |
| 6 | **`eeprom`** — dump خام لجداول المعايرة (PDACC، spur، NF cal) | `eeprom` | درايفَر فقط | `0ee0f61` |
| 7 | **`led`** — محرك أنماط LED يدوي (GPIO/LED) — إتمام البند المؤجل من v2 | `led` | درايفَر فقط | `eee7d99` |
| 8 | **`linkdiag`** — عدّادات link quality: retries + rate-direction (up/down) لكل peer | `linkdiag` | فيرموير + درايفَر | `6a23540` |
| 9 | **`beacon`** — كاشف فقدان الـ beacons (عداد غير مشروط + BMISS + blackbox type 9) | `beacon` | فيرموير + درايفَر | `0e23fba` |
| 10 | **`ratehist`** — histogram per-rate (att/err) صفحي 8 entries (36B payload) | `ratehist` | فيرموير + درايفَر | `814067d` |
| 11 | **`autold`** — adaptive ACK timeout في الفيرموير (governor على متوسّط RSSI، blackbox type 10) | `autold` | فيرموير + درايفَر | `c7ad03b` |
| 12 | **`sticky`** — حتى 3 ريجسترات `{reg,mask,bits}` تُعاد كتابتها كل `CUSTOM_TICK_MS` من الفيرموير نفسه | `sticky` | فيرموير + درايفَر | `751d065` |

### أوامر WMI الجديدة (v4.3)

| الأمر | الاتجاه | ملاحظة |
|---|---|---|
| `WMI_CUSTOM_LINKDIAG_CMDID` | host→target | رد 20B |
| `WMI_CUSTOM_BEACON_CMDID` | host→target | رد 12B |
| `WMI_CUSTOM_RATEHIST_CMDID` | host→target | صفحي 8 entries، رد 36B |
| `WMI_CUSTOM_AUTOLD_CMDID` | host→target | enable 0=query / 1=arm / 2=disarm+restore |
| `WMI_CUSTOM_STICKYREG_CMDID` | host→target | حتى 3 entries، رد 40B |

**الإجمالي: 51 أمر WMI** (31 رسمي + 20 مخصص).

### ملاحظة تشغيلية

- `autold` و`sticky` ميزات فيرموير-مقيمة لكنها **غير مغطاة في test-all.sh** (الجناح لا يقرأ الملفات الجديدة) — تحتاج تجربة ميدانية يدوية بعد الارتباط بشبكة.
- `sticky` بديل on-target لـ host re-assert worker (يوفّر USB traffic ويعمل حتى لو الـ host غير متابع).

---

## المشاكل التي ظهرت وكيف أُصلحت

### المشكلة 1 — فشل readback لـ `ack_timeout` (v4.2، محسوم)

**العرض:** كتابة `ack_timeout=200` تنجح، لكن القراءة بعد ~1 ثانية ترجع 16111 (القيمة الافتراضية).

**التشخيص:** instrumentation في مسارات `reg_write`/`reg_rmw` أظهر أن كل كتابات الـ host تصل الـ WMI بنجاح (`ovr=200`)، لكن كاتباً **غير متزامن على جهة الـ target** (الـ ROM) يعيد كتابة `AR_TIME_OUT` كل ما يعمل doze/wake أو channel config.

**الإصلاح (ثلاثي):**
1. substitution لحقل ACK في كل مسارات `reg_write`/`reg_rmw` (single + buffered) — أي كتابة على `0x8014` تُطبَّق فوق القيمة المطلوبة.
2. `delayed_work` يعيد فرض القيمة عبر `ath9k_wmi_longdist` كل 500ms طول ما الـ override مفعّل.
3. self-heal في مسار القراءة — يعيد الفرض قبل إرجاع القيمة.

**النتيجة:** القيمة تفضل 200 طول الاختبار (عبر scan وdoze/wake) — كان FAILان في الجناح → 0.

---

### المشكلة 2 — تعطيل الإقلاع: `Failed to read SREV register` (-95) — **الأخطر**

**العرض:** بعد deploy، الفيرموير يُنقل بنجاح (`Transferred FW ... size: 51200`) و`HTC initialized with 33 credits` ينجح، ثم:

```
ath: phyN: Failed to read SREV register
ath: phyN: Unable to initialize hardware; initialization status: -95
ath9k_htc: Failed to initialize the device
```

ولا تظهر interface. **الكارت "يتعطّل"** حتى إعادة تحميل الدرايفَر.

#### منهجية الـ bisect (بالترتيب)

| الخطوة | الفيرموير | الحجم | النتيجة | الاستنتاج |
|---|---|---|---|---|
| 1 | HEAD `751d065` (autold+sticky) | 51,200 | فشل | — |
| 2 | `eee7d99` (قبل الـ 5 ميزات fw) | 51,144 | نجح | المشكلة في الـ commits الجديدة |
| 3 | `814067d` (linkdiag+beacon+ratehist) | 51,172 | نجح | autold أو sticky هما المشتبه |
| 4 | `c7ad03b` (autold فقط) | 51,192 | فشل | autold هو المشكلة |
| 5 | ratehist + pad 20B → نفس الحجم 51,192 | 51,192 | **نجح** | **الحجم ليس السبب — المحتوى هو** |
| 6 | autold بدون `custom_autold_tick` call | 51,184 | فشل | الـ tick call ليس السبب |
| 7 | autold: wmi.h فقط (بلا كود if_ath.c) | 51,172 | نجح | wmi.h سليم |
| 8 | autold: globals فقط (بلا accumulation/handler) | 51,172 | نجح | الـ globals وحدها سليمة |
| 9 | autold: globals + RX accumulation | 51,172 | **فشل** | accumulation يبدو المشتبه |
| 10 | متغيران `used` غير مستخدمين فقط (.bss +8، **صفر كود**) | 51,172 | **فشل** | **الحجم/.bss هو السبب، لا الكود** |

الخطوة 10 هي المفتاح: فيرموير **متطابق بالكود** مع نسخة ناجحة، الفرق الوحيد 8 بايت `.bss` → فشل. إذن المشكلة في **حجم الذاكرة** لا في منطق autold.

#### السبب الجذري — حد `_bss_end` = 0x50DB20

`objcopy -O binary` يُنتج `fw.bin` من الأقسام المحمّلة فقط — **`.bss` (NOBITS) لا يدخل الملف**. لذلك حجم الملف (51,172) لا يتغير بين الناجح والفاشل. الفرق الوحيد في الملف هو **جدول `.bss` داخل `.rodata`**:

```
ناجح:  ... 0050 d7e0 0050 db20   (_bss_start=0x50D7E0, _bss_end=0x50DB20)
فاشل:  ... 0050 d7e0 0050 db28   (_bss_start=0x50D7E0, _bss_end=0x50DB28)
```

- `_bss_end ≤ 0x50DB20` → يقلع.
- `_bss_end ≥ 0x50DB28` → يفشل بـ SREV -95.

الحد 0x50DB20 هو **منطقة scratch خاصة بالـ ROM** (موثقة في linker script: "the last 8KB of RAM is reserved for ROM patches, customer DataSets"). عندما يتجاوز `_bss_end` هذا الحد، يصفّر `init_mem()` (أو الـ ROM نفسه) 8 بايت إضافية تحتوي بيانات الـ ROM → ينهار الإقلاع مبكراً قبل أن يجيب WMI على قراءة SREV.

`init_mem()` نفسه بريء (يصفّر `.bss` ثم الـ heap، والحالة النهائية للذاكرة متطابقة في الحالتين) — المشكلة أن `_bss_end`/`ALLOCRAM_START` يعبران حداً ثابتاً لا يتغير حجمه مع `.bss`.

#### الإصلاح — `rate_usage` من `u32[32]` إلى `u8[32]`

`custom_rate_usage` كان `a_uint32_t[32]` = **128 بايت `.bss`**، لكن معالج WMI كان يُثبِّت كل مدخل عند 255 عند الإرسال (`(c > 255 ? 255 : c)`). التخزين العريض هدر خالص.

- `ratectrl_11n_ln.c`: `a_uint32_t custom_rate_usage[32]` → `a_uint8_t[32]`، والتشبع `!= 0xFFFFFFFF` → `!= 0xFF`.
- `if_ath.c`: الـ extern + الـ handler يُرسلان u8 مباشرة (نفس سلوك السلك تماماً).

**وفّر 96 بايت `.bss`** → `_bss_end` نزل إلى **0x50DB20 بالظبط** (الحد الأقصى الآمن) → autold + stickyfits + الإقلاع ينجح.

**الكوميت:** `1381bb9` — "fw: shrink rate_usage counters to u8 to fit dram budget".

#### الدروس المستفادة (قواعد ذهبية جديدة)

1. **حد الـ dram هو `_bss_end ≤ 0x50DB20`** — ليس حجم الملف. `.bss` لا يدخل `fw.bin`، لذا `stat` على الملف لا يكشف التجاوز.
2. **افحص `_bss_end` بعد كل تغيير فيرموير** قبل النشر: `xtensa-elf-nm fw.elf | grep _bss_end`. يجب أن يبقى ≤ 0x50DB20.
3. **الهامش الحالي صفر** — أي ميزة فيرموير جديدة تحتاج `.bss` يجب أن توفّر مساحة أولاً (تقليص مصفوفة، إعادة استخدام عدّاد، أو ترقية حد الـ dram إن أمكن).
4. **الـ bisect بالمتغيرات الميتة (`__attribute__((used))`)** أداة حاسمة: أعاد إنتاج الفشل بـ 8 بايت `.bss` فقط، مُثبتاً أن الحجم لا الكود هو السبب — وفّر ساعات من تتبع منطق autold.
5. **حجم `.text`/irammargin ≈ 2,089B** — ميزانية IRAM لا تزال مريحة، لكن راقبها.

---

## ملخص حالة البناء (v4.3)

| المقياس | القيمة |
|---|---|
| حجم الفيرموير | 51,200 بايت |
| أوامر WMI | 51 (31 رسمي + 20 مخصص) |
| `_bss_end` | 0x50DB20 (الحد الأقصى — هامش صفر) |
| `.text` | 0x90A3 = 37,059B (هامش iram ≈ 2,089B) |
| نتيجة test-all.sh | **53 PASS / 0 FAIL** |
| debugfs knobs | ~35 ملفاً (منها 5 جديدة: linkdiag, beacon, ratehist, autold, sticky) |

آخر تحديث: 2026-12-28

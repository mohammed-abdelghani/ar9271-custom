# دراسة حالة هندسية: مشكلة WMI/USB في محوّل AR9271

> **النطاق:** TP-Link TL-WN422G v2 (`0cf3:1006`) — درايفر `ath9k_htc` مخصص v4.1 وفيرموير Xtensa مخصص v1.5.
> **المشكلة المحسومة:** موت عشوائي لقناة WMI/USB بعد عدد صغير من أوامر WMI المخصصة.
> **النتيجة:** السبب الجذري حُسم بدليل usbmon، وأُصلح في الفيرموير والدرايفر، ومُنع تكراره عبر suite قبول + probes + watchdog.
> **المصادر الأساسية:** [docs/10](10-debug-session-log.md)، [docs/12](12-thermal-batch.md)، [docs/13](13-wmi-wedge-root-cause.md)، [docs/14](14-stability-pass-final-20261115.md)، [scripts/](../scripts/README.md).

---

## 1) الملخص التنفيذي

أثناء إضافة ميزات مخصصة للفيرموير والدرايفر، ظهر عطل متقطع: بعد تشغيل المحوّل أو تنفيذ بعض أوامر debugfs/WMI المخصصة، كانت قناة التحكم تموت ويبدأ `custom_ping` وباقي الأوامر في timeout. الأعراض بدت عشوائية: "يموت بعد ~2 رد مخصص"، ثم يتعافى أحياناً بإعادة إقلاع الفيرموير، وأحياناً يتطلب فكاً فيزيائياً.

التحقيق لم يتوقف عند "الـ WMI بطيء" أو "الفيرموير معلق"؛ بل فُصلت طبقات المشكلة واحدة واحدة: هل الأمر وصل؟ هل الرد خرج من الفيرموير؟ هل وصل USB؟ هل المضيف أسقطه؟ هل المشكلة في عدد الأوامر أم في حجم الحزمة؟

الحسم النهائي كان أن **أي حزمة WMI control على EP3 IN يصل طولها الكلي على السلك إلى 64 بايت بالضبط يمكن أن يعلّق USB controller داخل الشريحة بعد إرسالها**. الرد قد يصل إلى المضيف بنجاح، لكن بعده يتوقف EP4 OUT عن ACK ويبث EP3 IN أخطاء `EOVERFLOW` كل ~2 ms، فتموت كل أوامر WMI التالية حتى إعادة تعداد USB/إقلاع الفيرموير.

الحل لم يكن "إعادة تشغيل أكبر" بل ضبطاً دقيقاً لميزانية الحزم: تقليص الردود الكبيرة تحت الحد، ومنع trailer الـ credit-report من دفع حزمة EP3 إلى 64 بايت، إضافة إلى تحصين مسار الردود وتشخيصه ومنع تكرار المشكلة عبر اختبارات قبول واسترجاع وsoak.

---

## 2) وصف المشكلة والأعراض

### 2.1 الأعراض المرصودة

- أوامر debugfs المخصصة مثل `custom_ping` و`rate_usage` و`rssi_hist` تعمل أحياناً وتهشل بـ timeout في أحيان أخرى.
- بعد الفشل، لا تقتصر المشكلة على الأمر الفاشل؛ بل تموت قناة WMI نفسها: الأوامر التالية كلها timeout.
- `dmesg` لم يكن كافياً في البداية لأن `CONFIG_ATH_DEBUG` غير مفعّل، لذلك رسائل timeout التقليدية لا تظهر.
- أحياناً يعيد الفيرموير الإقلاع ذاتياً بعد إعادة تعداد USB، وأحياناً تتطلب الحالة فكاً فيزيائياً.
- الاختبارات السابقة كانت تشير إلى أن المشكلة "عشوائية" أو مرتبطة بعدد الردود، لا بحجمها.

### 2.2 السياق الذي ولّد المشكلة

المشروع أضاف مجموعة كبيرة من أوامر WMI مخصصة لميزات firmware-resident: ping، rate usage، RSSI histogram، MAC filter، netflow، channel survey، thermal، blackbox وغيرها. كل أمر جديد يعني رد WMI جديداً يجب أن يمر عبر نفس المسار الحرج:

`debugfs → ath9k_htc/wmi.c → HTC → USB EP4 OUT → firmware WMI dispatcher → USB EP3 IN → driver → debugfs`

هذا جعل أي خطأ في حجم الحزمة أو في إدارة credits/ردود يظهر كـ "موت عشوائي" لأن الأعراض لا تظهر إلا عند combination معينة: أمر كبير + trailer موجود + توقيت معين.

---

## 3) البنية المعنية ومسار الحزمة

المسار الحرج للمشكلة هو مسار WMI control على USB:

- **EP4 OUT:** من المضيف إلى الشريحة، يحمل أوامر WMI.
- **EP3 IN:** من الشريحة إلى المضيف، يحمل ردود WMI وتقارير credits/interrupt.
- **HTC header:** 8 بايت.
- **WMI header:** 4 بايت.
- **payload:** بنية الرد الخاصة بالأمر.
- **credit-report trailer:** بيانات opportunistic تُلحق بالمساحة الفارغة في حزمة الصادر، لكنها قد تدفع الحجم فوق الحد.

القاعدة التي ثبتت لاحقاً:

> الحزمة الكلية على EP3 IN يجب أن تبقى **أقل من 64 بايت**. الوصول إلى 64 بايت بالضبط هو الحد الذي يعلّق USB controller بعد الإرسال.

```mermaid
sequenceDiagram
    participant D as debugfs/driver
    participant W as WMI/HTC host side
    participant U as USB EP4 OUT / EP3 IN
    participant F as firmware WMI dispatcher
    participant C as USB controller in AR9271

    D->>W: read rssi_hist / chan_survey / netflow
    W->>U: command on EP4 OUT
    U->>F: dispatch WMI command
    F->>U: reply on EP3 IN (HTC+WMI+payload+trailer)
    U->>C: transmit reply
    Note over C,U: if total wire size == 64B,<br/>reply may reach host then controller wedges
    W->>U: next WMI command on EP4 OUT
    U--xF: no ACK / command timeout
    Note over U: EP3 IN floods EOVERFLOW,<br/>EP4 OUT stops ACKing
```

---

## 4) منهجية الاكتشاف

### 4.1 مبدأ العمل

بدل تخمين السبب، قُسم التحقيق إلى أسئلة صغيرة قابلة للإثبات:

1. هل الأمر وصل إلى الفيرموير؟
2. هل الفيرموير ولّد الرد؟
3. هل الرد خرج فعلاً على USB؟
4. هل المضيف استلمه؟
5. هل المشكلة في العدد أم في الحجم؟
6. هل المسار كله ميت أم أمر واحد فقط؟

### 4.2 أدوات العزل

| الأداة | الدور في التحقيق |
|---|---|
| `probe-fresh-reload.sh` | إعادة تحميل نظيفة للدرايفر/الفيرموير مع عزل NetworkManager قبل الاختبار. |
| `probe-wmi-bisect.sh` | تشغيل عملية واحدة في كل مرة ثم فحص `wmi_diag` و`custom_ping` بعدها. يصنف النتيجة إلى: نجاح، فشل الأمر مع بقاء الهدف حياً، أو موت القناة. |
| `probe-reply-capacity.sh` | فحص فرضية استنفاد reply pool أو credits بعد عدد محدود من الردود. |
| `probe-usbmon-capture.sh` | التقاط usbmon على EP3/EP4 للإجابة على السؤال الحاسم: هل الرد خرج على السلك؟ |
| `probe-deploy-capture.sh` | مراقبة USB أثناء deploy لمعرفة إلى أي مرحلة يصل الإقلاع. |
| `wmi_diag` debugfs | عدادات محلية في المضيف: `tx_seq_id`, `last_seq_id`, `cmd_timeouts`, `rsp_count`, آخر أمر فاشل وسببه. |
| `custom_ping` debugfs | اختبار round-trip حقيقي عبر WMI بعد كل عملية مشبوهة. |
| `test-all.sh` | suite قبول مع `health()` gates بين الأقسام لكشف أول نقطة موت بدل 13 timeout صامت. |

### 4.3 الفرضيات التي فُحصت واستُبعدت أو ضُيّقت

| الفرضية | كيف فُحصت | النتيجة |
|---|---|---|
| استنفاد reply pool في `wmi_cmd_rsp` | عدادات `rsp_allocfail` + probes سعة الردود | وُجدت مشكلة حقيقية سابقة وعولجت، لكنها ليست الـ wedge النهائي. |
| استنزاف credits بسبب telemetry دورية | سحب الإرسال الدوري + مراقبة الأوامر بعد الاتصال | كانت مشكلة حقيقية سابقة، لكن الـ wedge استمر بعدها. |
| فشل تخصيص/نسخ في مسار الرد | فحص `WMI_AllocEvent`, `put_tail`, guards | أُضيفت حماية، لكنها لم تفسر الموت المعتمد على الحجم. |
| `custom_rx_hooks=1` هو السبب | اختبار runtime `hooks 0/1` | الخطافات أعادت إنتاج التوقيع في جلسة سابقة، لكنها كانت سياقاً/محفزاً لا السبب الجذري للحجم. |
| المضيف أسقط الرد أو parser أخطأ | usbmon + `wmi_diag` + `custom_ping` | الرد وصل إلى المضيف؛ المشكلة بعد الإرسال. |
| العدد الكلي للأوامر هو السبب | 842+ أمر init نجحت بصفر timeouts | العدد ليس المتغير الحاسم؛ الحجم هو المتغير. |

### 4.4 نقطة التحول: usbmon

الأداة الحاسمة كانت `probe-usbmon-capture.sh`. التسلسل التقريبي للـ wedge كان:

```text
SUB-OUT ep4  command rssi_hist
C   o  ep4                    ← command reached target
RCV-IN  ep3  reply 64B        ← reply came back complete and correct
SUB-OUT ep4  next command     ← no "C o" afterwards: target stopped ACK
then: many RCV-IN ep3 status=-75 (EOVERFLOW), length 0, every ~2ms
```

هذا نقل التحقيق من "الفيرموير لا يرد" إلى "الرد خرج لكن USB controller دخل حالة jam بعد حزمة 64B".

---

## 5) الدليل والحسم

### 5.1 النتيجة الحاسمة

الرد المشكوك فيه كان **64 بايت على السلك بالضبط**:

`8B HTC header + 4B WMI header + 48B RSSI bins + 4B credit-report trailer = 64B`

الحزمة نفسها كانت تصل إلى المضيف، لكن بعدها:

- EP4 OUT يتوقف عن ACK.
- EP3 IN يبث `EOVERFLOW` (`status=-75`) بشكل متكرر.
- كل أمر WMI تالٍ يعلق حتى timeout.
- في بعض الحالات تعيد الشريحة الإقلاع عبر USB re-enumeration، وفي الحالات الأعمق تتطلب فكاً فيزيائياً.

### 5.2 الأوامر التي كانت فوق الحد

| الأمر | payload قبل الإصلاح | الحجم على السلك قبل trailer | مع trailer | المشكلة |
|---|---:|---:|---:|---|
| `rssi_hist` 48 bins | 48B | 60B | **64B** | wedge عندما يوجد credit trailer |
| `chan_survey` قديم (`nf` s16) | 52B | **64B** | 68B | wedge دائم |
| `netflow` قديم (entry فعلي 12B) | 52B | **64B** | 68B | wedge دائم |

ملاحظة مهمة: القاعدة القديمة كانت تقول "سقف الرد 64B payload"، لكن الدليل أوضح أن المطلوب هو أن تبقى **الحزمة الكلية على السلك أقل من 64 بايت**؛ والـ 64B-تماماً هو الحد المعلّق.

### 5.3 السبب الجذري

> أي حزمة WMI control على EP3 IN يصل طولها الكلي إلى 64 بايت بالضبط يمكن أن يعلّق USB controller داخل AR9271 بعد إرسالها.

هذا سلوك على مستوى firmware/USB controller/ROM-side path؛ لذلك الحل داخل حدود المشروع هو **تجنب توليد حزمة بهذا الحجم**، لا إصلاح ROM نفسه.

---

## 6) الحل الهندسي

### 6.1 الإصلاح المباشر للـ wedge

| # | التعديل | الملف/المسار | الأثر |
|---|---|---|---|
| 1 | إضافة `HTC_EP3_SAFE_PACKET 60` وتقييد المساحة المتاحة لـ credit-report trailer على `HIF_USB_PIPE_INTERRUPT` | firmware `target/htc/htc.c` | حزم EP3 تبقى ≤60B؛ credits المعلقة تُؤجل للحزمة التالية بدل دفع الحجم إلى 64B. |
| 2 | تصغير `chan_survey`: تحويل `nf` من s16 إلى s8 مع clamp في handler | firmware `wmi.h` + `if_ath.c`، driver `wmi.h`/`wmi.c`/`htc_drv_debug.c` | payload من 52B إلى 38B؛ wire من 64B إلى 46B. |
| 3 | تصحيح `netflow`: entry فعلي 10B كما كان مقصوداً، مع `bytes` بوحدة 256B saturating | firmware `wmi.h` + `if_ath.c`، driver `wmi.h`/`wmi.c`/`htc_drv_debug.c` | payload من 52B إلى 44B؛ wire من 64B إلى 56B. |
| 4 | الإبقاء على `rssi_hist` 48 bins لكن منعه من الوصول إلى 64B عبر cap الـ trailer | firmware `htc.c` + `wmi.h` | الرد يصبح 60B على السلك بلا trailer، ويبقى تحت الحد. |

الأدلة البرمجية الحالية:

- `HTC_EP3_SAFE_PACKET` ومنطق cap في `_HTC_SendMsg`: [htc.c](../sources/open-ath9k-htc-firmware/target_firmware/magpie_fw_dev/target/htc/htc.c#L324-L341)
- تعريفات الردود المصغّرة وتعليقات الحدود: [wmi.h](../sources/open-ath9k-htc-firmware/target_firmware/wlan/include/wmi.h#L526-L555)
- handlers الخاصة بـ netflow/chan_survey: [if_ath.c](../sources/open-ath9k-htc-firmware/target_firmware/wlan/if_ath.c#L2574-L2630)
- تحويلات الدرايفر المقابلة: [wmi.c](../sources/linux-6.12.116-ath9k/drivers/net/wireless/ath/ath9k/wmi.c#L707-L752)

### 6.2 تحصينات مسار الردود والـ WMI

هذه ليست كلها سبب الـ wedge، لكنها كانت ضرورية لجعل المشكلة قابلة للتشخيص ولمنع أعطال مجاورة:

- **فشل `WMI_AllocEvent` أصبح رقيقاً:** بدل `adf_os_assert(0)` الذي يعلّق الشريحة، يُسجَّل الفشل ويُسقط الرد بينما تبقى الشريحة حية.
- **guards على حجم الرد و`put_tail`:** الردود oversized أو التي لا يمكن تخصيص tail لها تُسقط بأمان بدل corruption/assert.
- **سحب telemetry الدورية:** كانت تستنزف credits على CTL endpoint وتجمّد مسار الردود بعد ~1400 event؛ العدادات بقيت محفوظة والرجوع لاحقاً بتصميم pull-based.
- **`wmi_diag`:** عدادات محلية في الدرايفر تكشف هل host seq يتجمد، هل timeouts تزيد، وهل `tx_seq - timeouts == rsp_count`.
- **custom ping reply يحمل diag counters:** يمنح فحصاً round-trip حقيقياً مع صحة target-side.
- **فحص ريجيستر صارم:** `dbg_reg_read/write/rmw_verify` مع `ps_wakeup/ps_restore` وretry، وإرجاع errno حقيقي بدل sentinel values مثل `63` أو `0xFFFFFFFF`.
- **إصلاح `ack_timeout` read:** القراءة صارت query بقيمة 0 بدل قيمة تدميرية كانت تعيد كتابة 255.

### 6.3 استقرار جانبي على المضيف

بعد حسم السبب الجذري، أُضيفت طبقة resilience لتقليل أثر أي wedge/تعليق مستقبلي:

- قاعدة udev تعطّل USB autosuspend لجهاز `0cf3:1006` فقط: [91-ath9k-htc-stability.rules](../scripts/udev/91-ath9k-htc-stability.rules)
- تعطيل power save في NetworkManager وتقليل spikes المرتبطة بالاستيقاظ.
- خيارات modprobe دائمة: `use_dev_fw=1`, `ps_enable=0`, `btcoex_enable=0`, `nohwcrypt=1`.
- خدمة systemd `ath9k-watchdog.service` مع كشف: ping fail + counters frozen → unbind/bind → NM reconnect → usbreset → نصيحة physical replug.
- boot probe يسجل نسخة الفيرموير والـ params بعد كل إقلاع.

هذه الطبقة لا تصلح ROM/USB controller، لكنها تقلل probability وتسرّع recovery وتمنع الخلط بين مشكلة driver/userspace ومشكلة USB/firmware.

---

## 7) اختبار منع التكرار

### 7.1 اختبارات القبول الفورية

الهدف: إثبات أن كل أوامر WMI المخصصة، خصوصاً التي كانت historical killers، تعود وتبقى القناة حية.

```bash
sudo ./scripts/test-all.sh
```

الـ suite تتضمن:

- `health()` قبل البداية وبين الأقسام الحرجة.
- ping round-trip حقيقي مع تحقق `echo`, `pong`, `allocfail`.
- `rssi_hist` — القاتل التاريخي — متبوعاً مباشرة بـ health gate: إذا رد 60B وما زال يعلّق، تتوقف المجموعة فوراً.
- `chan_survey` و`netflow` بعد تصغيرهما.
- sanity gates تمنع reporting أرقام مستحيلة أو parser artifacts.
- wrap-aware u16 delta لعدّادات `cmd_timeouts`.
- invariant check: `tx_seq_id - cmd_timeouts == rsp_count`.
- NF honesty gate: القيم خارج نافذة 9271 (-127..-116 dBm) تُعامل كغير معايرة/مشبوهة بدل قبولها كقياس.

النتيجة الموثقة بعد الإصلاحات:

- **53 PASS / 0 FAIL** (بعد حل `ack_timeout` في v4.2).
- **صفر WMI timeouts** عبر الأقسام.
- `ack_timeout` كان FAILين موثقين لأن `0x8014` يعاد كتابته من mac80211/ROM shadow؛ حُل بإعادة فرض دورية عبر WMI (re-assert) بدل محاولة منع الكتابة — انظر docs/13.

### 7.2 اختبارات العزل والتشخيص

تُستخدم هذه الاختبارات عند أي أمر WMI جديد أو أي اشتباه في regression:

```bash
sudo ./scripts/probes/probe-fresh-reload.sh
sudo ./scripts/probes/probe-wmi-bisect.sh
sudo ./scripts/probes/probe-reply-capacity.sh
sudo ./scripts/probes/probe-usbmon-capture.sh
```

الاستخدام الأمثل:

- `probe-fresh-reload.sh`: بداية نظيفة بلا تدخل NM.
- `probe-wmi-bisect.sh`: يحدد أي عملية بالضبط تقتل القناة.
- `probe-reply-capacity.sh`: يفرّق بين pool/credits death وبين packet-size wedge.
- `probe-usbmon-capture.sh`: يثبت هل الرد غادر الشريحة أم لا، ويكشف طوله على السلك.

### 7.3 اختبار التعافي والمراقبة

```bash
sudo ./scripts/ath9k-watchdog.sh --selftest
sudo ./scripts/soak-2h-v2.sh
```

- `--selftest` يختبر منطق الكشف وسلّم الاسترجاع dry-run: definite stall، association problem بدون reset، وrate limiting.
- `soak-2h-v2.sh` يراقب ping كل 10s، وload blocks كل 5 دقائق، وأخطاء dmesg، وعدد triggers للـ watchdog.
- خلال soak run 1 وقع hang حقيقي؛ الـ watchdog كشفه خلال ~15-20s ونفذ ladder، مما أدى إلى تحسين v4.2 بإضافة NM reconnect قبل usbreset وإعادة اشتقاق gateway كل فحص.

### 7.4 قاعدة قبول لأي أمر WMI جديد

قبل دمج أي reply جديد:

1. احسب الحجم الكلي على السلك:
   `8B HTC + 4B WMI + payload + trailer`.
2. يجب أن يكون **أقل من 64B**؛ والأفضل ≤60B لترك هامش.
3. إذا كان payload كبيراً، صمّم pagination أو compression أو إحصاء مختصر بدلاً من reply واحد.
4. أضف health check بعد قراءة الأمر في `test-all.sh`.
5. إذا كان Reply قريباً من الحد، شغّل `probe-usbmon-capture.sh` كدليل wire-level.
6. لا تعد تفعيل events دورية على CTL endpoint بدون إعادة حساب رصيد credits.
7. لا تعِد `custom_rx_hooks=1` كـ default؛ هو أداة bisect فقط حتى يثبت استقراره.

---

## 8) الدروس المستفادة وقواعد التصميم

1. **الحجم على السلك هو ما يهم، لا حجم payload نظرياً.** يجب حساب HTC + WMI + payload + trailer معاً.
2. **64B-تماماً حد خطر، ليس حد أمان.** القاعدة العملية: إبقاء EP3 ≤60B.
3. **الأعراض "العشوائية" غالباً موجودة في طبقة لم تُراقب بعد.** usbmon نقل الشك من firmware logic إلى USB wire behavior.
4. **الفصل بين host-local diagnostics وwire-level truth ضروري.** `wmi_diag` يقول ما يظنه المضيف؛ usbmon يقول ما حدث فعلاً.
5. **الردود يجب أن تفشل رقيقاً.** أي assert/corruption في reply path يحوّل خطأ WMI إلى hang كامل للشريحة.
6. **الأدوات يجب أن تصنف A/B/C.** النجاح، فشل الأمر مع حياة الهدف، وموت القناة ليست نفس النتيجة.
7. **الاختبارات يجب أن تكشف أول نقطة موت.** health gates بين الأقسام أفضل من 13 timeout في النهاية.
8. **الاستقرار يحتاج طبقات.** الإصلاح الجذري في firmware/driver + resilience في host watchdog + persistence في udev/modprobe/NM.
9. **القياسات يجب أن تكون صادقة.** القيم المستحيلة أو sentinel values يجب أن تفشل الاختبار بدل أن تُعرض كبيانات.
10. **بعض القيود لا تُحل من طرف المشروع.** jam عند 64B داخل USB controller/ROM لا يمكن إصلاحه من الفيرموير؛ يمكن فقط تجنبه.

---

## 9) القيود المتبقية بصراحة

- **آلية jam عند 64B داخل ROM/USB controller غير قابلة للإصلاح من طرف المشروع**؛ التخفيف الوحيد هو عدم توليد حزم بهذا الحجم.
- ~~**`ack_timeout` لا يحتفظ بقيمة end-to-end**~~ — **حُل في v4.2:** كاتب الـ ROM غير المتزامن لا يمكن منعه، فالدرايفر يعيد فرض القيمة كل 500ms عبر `ath9k_wmi_longdist` ويصحح القراءة قبل إرجاعها (self-heal). الجناح الكامل 53 PASS / 0 FAIL.
- **NF على راديو idle غير مرتبط قد يكون غير معاير:** القيمة حقيقية من الريجيستر لكنها تحتاج beacon/channel sampling؛ عند الارتباط تكون داخل نافذة الجودة.
- **`thermal avg_rssi` يبقى 0 مع `custom_rx_hooks=0`:** العينات تعتمد مسار RX hooks المعطل افتراضياً.
- **RTT spikes نادرة بدون loss** لوحظت في كل الإعدادات؛ الحكم الحالي بيئي/مزدحمة airtime لا عيب adapter.
- **إثبات استمرارية الفيرموير عبر reboot** يحتاج فحص `/var/log/ath9k-boot.log` بعد إعادة تشغيل فعلية كما هو موثق في docs/14.

---

## 10) المراجع والأدلة

### الوثائق

- [docs/10 — debug session log](10-debug-session-log.md):timeline الأعطال الأربعة والقواعد الذهبية.
- [docs/12 — thermal batch](12-thermal-batch.md): إعادة إنتاج wedge مع `custom_rx_hooks=1` وتحويلها إلى runtime bisect tool.
- [docs/13 — WMI wedge root cause](13-wmi-wedge-root-cause.md): الدليل الكامل، جدول الأوامر، الإصلاحات، ونتائج الاختبار.
- [docs/14 — final stability pass](14-stability-pass-final-20261115.md): جدول التغييرات، watchdog live event، soak، وrevert instructions.

### السكربتات

- [scripts/test-all.sh](../scripts/test-all.sh): suite القبول مع health gates.
- [scripts/ath9k-watchdog.sh](../scripts/ath9k-watchdog.sh): watchdog واكتشاف/استرجاع.
- [scripts/soak-2h-v2.sh](../scripts/soak-2h-v2.sh): soak stability.
- [scripts/probes/probe-wmi-bisect.sh](../scripts/probes/probe-wmi-bisect.sh): عزل A/B/C لكل عملية.
- [scripts/probes/probe-usbmon-capture.sh](../scripts/probes/probe-usbmon-capture.sh): الدليل wire-level الحاسم.
- [scripts/probes/probe-reply-capacity.sh](../scripts/probes/probe-reply-capacity.sh): فحص reply pool/credits.
- [scripts/probes/probe-fresh-reload.sh](../scripts/probes/probe-fresh-reload.sh): reload نظيف مع NM isolated.
- [scripts/udev/91-ath9k-htc-stability.rules](../scripts/udev/91-ath9k-htc-stability.rules): منع USB autosuspend.

### نقاط الكود الرئيسية

- firmware EP3 safe cap: [htc.c](../sources/open-ath9k-htc-firmware/target_firmware/magpie_fw_dev/target/htc/htc.c#L324-L341)
- firmware reply structs: [wmi.h](../sources/open-ath9k-htc-firmware/target_firmware/wlan/include/wmi.h#L526-L555)
- firmware handlers: [if_ath.c](../sources/open-ath9k-htc-firmware/target_firmware/wlan/if_ath.c#L2574-L2630)
- driver WMI conversions: [wmi.c](../sources/linux-6.12.116-ath9k/drivers/net/wireless/ath/ath9k/wmi.c#L707-L752)
- driver debugfs reads: [htc_drv_debug.c](../sources/linux-6.12.116-ath9k/drivers/net/wireless/ath/ath9k/htc_drv_debug.c#L971-L1064)
- driver health/diag: [htc_drv_debug.c](../sources/linux-6.12.116-ath9k/drivers/net/wireless/ath/ath9k/htc_drv_debug.c#L111-L156)

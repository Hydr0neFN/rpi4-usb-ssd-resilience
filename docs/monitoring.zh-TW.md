[回到 README](../README.zh-TW.md)

# 監控：別讓警報變成放羊的孩子

## 已經修好的故障，不要叫人

上線第一天，分段復原流程跑了 17 次，17 次都成功（後來沒能一直這樣，見 [recovery.zh-TW.md](recovery.zh-TW.md)）。但每一次成功也都往手機推了一則通知，因為健康檢查是盯著「症狀計數器」發警報，沒在看最後結果。一整晚的「I/O error delta 12 (warning 1/3)」推播，只會訓練人隨手滑掉——真正要緊的那一則就是這樣被漏掉的。

經過一次真實事故考驗後，留下這幾條原則：

- **復原成功 → 寫 log，不通知。** 修好就沒事，不用當事件。
- **復原失敗 → 立刻通知**，而且要說清楚還有什麼能用。「系統沒事、root 在 SD 上、qbittorrent 停著」可以處理；「I/O error delta 12」不行。
- **看頻率，不看單次 → 通知一次。** 一小時掉三次，代表硬體快死了，即使每次都被修好。上限一小時一則。
- **每日摘要在沒事的日子保持安靜。** 沒東西回報才是常態，定時送一則「一切正常」只是在訓練人忽略你。

[`scripts/ssd-linkwatch.sh`](../scripts/ssd-linkwatch.sh) 負責斷線計數和頻率警報；[`scripts/ssd-report.sh`](../scripts/ssd-report.sh) 負責隨時查詢和每日摘要。兩個都把資料寫在 **SD 卡**上，被診斷的硬碟消失了，證據還在。

## 健康檢查反過來搞出故障的兩個案例

以下兩件都在這台機器上抓到，問題都出在監控本身，與硬體無關，而且都屬於只在正式環境才會冒出來的那種問題。

**算 log 行數的檢查，算的不是事件次數。** I/O 健康檢查原本是對 kernel ring buffer 做累加式 `grep -c`，pattern 裡有 `reset SuperSpeed`。每次重新列舉會吐四行，所以每次斷線都被算兩次——而一次普通的維護性重插會產生 ~20 次重新列舉，分數直接跳到 delta 104。這個數字超過了立即告警的門檻，於是寫出警報檔，而每週的 root 備份只要看到那個檔案就拒絕執行。一則誤報就這樣默默把備份廢掉了。現在 link 事件交給專門數獨立事件的 watcher；健康檢查只數真正的 I/O 故障。

**只是為了用某個 CLI 而裝套件，卻可能順便啟動一個會污染健康訊號的 daemon。** `smartmontools` 是為了拿 `smartctl` 做上面的診斷才裝的。它同時啟動了 `smartd`，而 `smartd` 沒辦法監控這顆 USB 橋接器後面的硬碟，啟動一秒後就以 `status=17`、*"No devices to monitor"* 結束。這件事本身無害——問題出在對外 heartbeat 的 degraded 旗標是看 `systemctl --failed` 有沒有列出東西。接下來十小時的每一次 ping 都帶著 failure 後綴。外部 watchdog 是邊緣觸發，寄了一封信之後就安靜了，也就是說**降級通報這條路已經被占滿了：之後真的出事，訊號也不會有任何變化。**

卡住的警報比沒有警報更糟，因為它看起來像警報。由此得出兩條規則：在一台健康訊號取自 `systemctl --failed` 的機器上跑完 `apt install`，離開前先看一次 `systemctl --failed`；還有，這類問題不要用忽略清單解決，因為忽略清單只會愈來愈長，dead man's switch 就是這樣慢慢失效的。不會動的東西直接 disable——命令列上的 `smartctl` 不受影響，而這些腳本也只用到這條 SMART 路徑。

## 把「警報跟著機器一起死」這句話補完

機器自己發的警報，會跟著機器一起死。這次遇到的是比較輕微的版本：`ha-alert.sh` 只走 Home Assistant，而 HA 就跑在這台機器上、資料庫在這顆 SSD 上。偏偏儲存故障最容易讓回報它的那則警報發不出來。

這次警報有送到（HA core 還活著，只有 recorder 的 DB bind 被切斷）。但腳本用的是 `curl -s`，401 和成功送達看起來一模一樣，而且沒有第二條路。現在有兩條：

```
Path 1  curl -f → Home Assistant (push + persistent notification)   only 2xx counts
Path 2  tried ONLY when path 1 did not demonstrably succeed
        └─ the heartbeat Worker's /fail endpoint → email (a path off this machine)
every alert is appended to /var/lib/ha-alert.log:
        HA-OK │ HA-DOWN fell back │ UNDELIVERED
```

事後檢討不能建立在「通知有送出去」這個前提上，所以本機 log 無條件寫。另外，URL 帶著 `?token=`，`/fail` 後綴要接在 **path** 上，不能接在整串字串的尾巴——否則 token 會掉進 query value，每一次降級 ping 都 403。這個 repo 已經踩過一次這個 bug。

最後，`heartbeat.sh` 補上兩個本來就該有的 fail 條件。它一直有在 body 裡寫 `ssd=DOWN`，但那從來沒觸發 `/fail`。這次會 ping `/fail` 純粹是復原 unit 剛好進了 failed 狀態——**如果它只是安靜地重試，body 會寫著 `ssd=DOWN`，也不會有人收到通知。** 現在 `ssd=DOWN` 和任何一個 bind 沒掛上都各自觸發 `/fail`，開機後有 180 秒 grace，避免重開機誤報；body 另外帶 `dev=`（當下的 `/dev` 節點）和 `binds=ok/total`，因為「有掛載」和「資料在服務找得到的地方」是兩個不同的問題。

## 另外兩件值得照抄的事

**沒檢查過的 watchdog，等於沒有 watchdog。** BCM2835 硬體 watchdog 的計數器上限大約 15 秒——`cat /sys/class/watchdog/watchdog0/timeout`。在這台機器上我要 10 秒，systemd 回報 15 秒。設完要看實際拿到多少，並照硬體上限規劃。

**機器發得出的每一則警報，都會跟著機器一起死。** 通知只要經過跑在**這台機器上**的服務，遇到停電、記憶卡壞掉、kernel 卡死，你就什麼都收不到。要在外面加一個 heartbeat，讓「沒聲音」本身變成警報。[`cf-heartbeat/`](https://github.com/Hydr0neFN/hinet-dual-path-probe/tree/main/cf-heartbeat) 就是做這件事的小型 Cloudflare Worker：KV 記 last-seen、Cron Trigger 發現沉默、Email Routing 寄信。

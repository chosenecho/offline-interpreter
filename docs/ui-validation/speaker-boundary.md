# 双人示例 02 的换人边界

## 已确认的错位

使用[三档对照记录](latency.md)中的 986D 调试包、同一份合成英文音频和对应参考文件。按归一化后的 81 个单词计数，从 1 开始编号。第二轮 B 在第 25 词结束，第三轮 A 从第 26 词说「That is great news.」，接着说 11 词的问句。参考换人位置为 11、25、40、54、67，位置表示已说完的累计词数。

| 请求档位 | 短句报告时间 ms | 上一段、短句、问句的 recordId | 说话人 | 被错分的词 |
| --- | --- | --- | --- | --- |
| FAST | 10283–11283 | 5、5、6 | B、B、A | 26–29 |
| BALANCED | 10324–11324 | 17、17、18 | B、B、A | 26–29 |
| LONG | 10441–11441 | 11、12、12 | B、A、A | 无 |

三份结果的识别词流、两个声音、七个翻译段、六张字幕卡都一致。FAST 与 BALANCED 的第二次换人落在第 29 词后。核对 turns 和最终 subtitles 的原文与归属，二者在同一位置错位。113C 的两次原样回放也在第 29 词后换人。引擎导出结果已经包含差异，无法用页面合卡单独解释。引擎生成 turns 时，如果提交记录缺少说话人，会回填该卡最终标签（core_session.cpp:2725–2736），两层标签并非完全独立证据。每档只测一次，请求值不能证明实际后端参数，也不足以建议修改默认档位。

## 旧评分为何漏报

锁定引擎 c8a513f 的 tools/score_replay.py:157–205 对齐三种不同对象。

1. WER 比较完整识别词流，三份均为 0。missingRefBoundaries 只比较段尾的累计词数。三个输出都在第 25 词后结束一段，并在第 29 词后多结束一段，所以漏边界 0、新增边界 1，均不检查段尾是否换人。
2. 字段 der 给每个参考轮次挑一个最佳输出段，得分为去重词集合覆盖比例 × 0.65 加参考时间覆盖比例 × 0.35。最佳分至少 0.25 才计入。参考第三轮的短句与后续问句得分依次为 FAST 0.2437 与 0.7362、BALANCED 0.2468 与 0.7331、LONG 0.2555 与 0.7318。三次都只选归属 A 的后续问句。
3. 最优标签置换后，分母是匹配到的参考轮数，本例为 6。六轮的代表段全对，故 der 为 1 − 6/6 = 0。它没有按说话时长或单词对齐计错。另以一一映射比较完整词流，两份错例各有 4/81 词归属错误，约 4.94%。这个数不能当作时间加权 DER。

## 从代码到待验证假设

以下均为 offline-interpreter-engine 的文件。核对本机 b5ba5f8 与锁定提交 c8a513f，下列涉及的代码一致。

- src/sentence_committer.cpp:519–584 估计提交边界，部分批次按文本长度分配时间。src/core_session.cpp:1393–1412、1780–1805 使用提交句的起止位置切取音频。满足条件的单次最终提交也可用整段分析。三档中涉及错位的连续三段在各自运行内共用一个 segmentId。
- src/core_session.cpp:1519–1558 传空掩码给 CAM++。include/offline_ai/audio_dsp.h:121–159 使用高通、20 ms 帧能量和短间隙填补提取有效声音。src/campp_engine.cpp:74–82 在提取后的有效时长低于 0.90 秒时标记 low_quality。
- src/core_session.cpp:1827–1863 先继承当前卡的说话人。已有发言的卡若未通过 src/speaker_clusterer.cpp:300–311 的 should_split_sentence_card，就不会沿此分支切去新卡。low_quality 会在比较向量前直接拒绝；质量通过后仍要检查相似度、候选差距等条件。短句继承 B 而后续长句切回 A 与这一路径相容。

**无法证明真机取样范围等于报告区间。** 实时回放以 640 样本为一帧，每 40 ms 投送，首帧立即送入（core_session.cpp:2666–2679）。预卷含触发帧（vad_endpoint.cpp:127–134），流式起始时间取当前墙钟减预卷时长（core_session.cpp:998–1008）。报告还对秒数取整、钳制上下界并减回放起始墙钟（1817–1825、2745–2756）。实际切片使用相对缓冲区的样本编号，含向下与向上取整、重叠前缀及回退处理（146–163）。帧投送、调度和缓冲起点都可能带来差异，不能直接加减固定偏移校正。

## 主机最小对照

用原 PCM 的报告起点近似定位，取 16000 个样本。调用锁定版本的 extract_masked_clean_speech。按上述 0.90 秒条件标记质量，再将两个单位正交向量分别作为 A、B，当前人为 B，候选向量设为完全匹配 A，调用实际 should_split_sentence_card。此处只检验短句质量条件能否单独阻断切换，没有运行 CAM++ 模型。下表为保留 1000 ms 窗长、平移窗口后的有效时长，单位 ms。

| 请求档位 | −20 | −15 | −10 | −5 | 0 | +5 | +10 | +15 | +20 |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| FAST | 760 | 760 | 760 | 760 | 780 | 780 | 780 | 780 | 800 |
| BALANCED | 800 | 800 | 800 | 820 | 820 | 820 | 820 | 840 | 840 |
| LONG | 900 | 880 | 880 | 880 | 900 | 940 | 940 | 940 | 960 |

零偏移时，FAST 和 BALANCED 即使向量完全匹配 A 也不切换，LONG 可切换。LONG 窗口早 5–15 ms 就跌至 880 ms，早 20 ms 却回到 900 ms。重建结果对齐方式敏感，不能据此断定真机触发了该条件。

本机证据根目录为 C:/Temp/ear-extra-1797315631435。参考文件为 fixtures/02_two_speaker_dialog.ref.json，PCM 的 SHA-256 为 16ade3a88c0bc3250f0e826e98feaf3d3c4306e15141d9ee739591e91c9b889d。三个子目录依次为 ear2352e2adcfe4FAST_b、ear948022a69893BALANCED_b、earf55e503536caLONG_b，分别保留 request.json 和 metrics.json。在应用仓库根目录可复核边界和本机离线对照。

~~~powershell
$d = 'C:/Temp/ear-extra-1797315631435'
$ref = "$d/fixtures/02_two_speaker_dialog.ref.json"
python -B tools/replay_latency.py "$d/ear2352e2adcfe4FAST_b/metrics.json" "$d/ear948022a69893BALANCED_b/metrics.json" "$d/earf55e503536caLONG_b/metrics.json" --reference $ref
python -B C:/Temp/ear-speaker-boundary-1215/compare.py
& C:/Temp/ear-speaker-boundary-1215/check.exe "$d/fixtures/02_two_speaker_dialog.pcm" 10283 10324 10441
~~~

后两项依赖本机临时文件。check.cpp 与锁定版本的 include、src/speaker_clusterer.cpp 同在该目录，以 g++ -std=c++17 -Iinclude check.cpp src/speaker_clusterer.cpp -o check.exe 构建。

## 下一步验收

1. 仅在调试文件回放记录每个提交句的 segmentId、recordId、原始文件切片首尾样本号、是否使用整段分析、有效样本数、low_quality、切换前后标签和拒绝原因。进入相似度比较时补充首选相似度与差距。区分提交时的空标签和最终卡片回填，不保存原始向量或新增音频。
2. 用相同 PCM 分档重复回放，核对真实样本区间和有效时长。若错例实际通过质量门槛，继续检查候选相似度、差距及卡片回填。若确实因时长被拒，先核查估计边界与实际送帧时间，再评估是否有必要做局部重判。保留现有阈值。
3. 只在参考和识别词流逐词一致时严格核对 turns 与 cards 两层的五个换人位置。加入同一人连续短句、短停顿和多人交替对照，检查错误换人和漏换人。词流不一致、缺标签或缺句时标为不可对齐，不能记作零错误。

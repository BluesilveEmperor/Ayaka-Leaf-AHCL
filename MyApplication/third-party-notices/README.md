# 随源码附带的第三方许可正文

本目录原用于从已恢复的锁定依赖中原样复制第三方许可正文，
[manifest.json](manifest.json) 为每份文件记录来源仓库、不可变提交、上游路径、
链接和 SHA-256。

US0 转型（T081）后 AHCL 为纯 ArkTS 应用：LWJGL、渲染栈、音频栈等
native 依赖及其许可正文附件已随 MC 运行链整体移除，当前不再随源码分发
任何第三方许可正文副本，manifest 的 `files` 列表因此为空。
`node tools/check-public-release.mjs` 会核对 manifest 与实际附件的一致性。

若未来重新引入第三方二进制或源码依赖，须同步恢复对应许可正文、
manifest 条目与重建脚本。本目录不是历史 Native、JAR、SDK 或运行时
分发物的完整许可审查报告。

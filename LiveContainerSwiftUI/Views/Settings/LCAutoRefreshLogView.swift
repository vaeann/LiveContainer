//
//  LCAutoRefreshLogView.swift
//  LiveContainerSwiftUI
//
//  静默续签调试日志页（Ann 2026-12-09）：看引擎写在
//  App Group 下 autorefresh.log 的逐行记录，右上复制
//  全部 / 清空。照保活日志页（LCKeepAliveLogView）的
//  模式：只显示尾部 300 行（单 Text 全量渲染会空白，
//  2026-11-22 实测），复制仍导出全文。
//

import SwiftUI

struct LCAutoRefreshLogView: View {
    @State private var fullText = ""
    @State private var displayText = ""
    @State private var totalLines = 0

    private static let displayLineLimit = 300

    var body: some View {
        Group {
            if fullText.isEmpty {
                Text("lc.autoRefresh.logEmpty".loc)
                    .foregroundColor(.secondary)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if totalLines > Self.displayLineLimit {
                            Text(String(format: "lc.autoRefresh.logTailNote".loc, Self.displayLineLimit))
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Text(displayText)
                            .font(.system(size: 11, design: .monospaced))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .textSelection(.enabled)
                    }
                    .padding(8)
                }
                .refreshable {
                    reload()
                }
            }
        }
        .navigationTitle("lc.settings.autoRefreshLog".loc)
        .toolbar {
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                Button(role: .destructive) {
                    // 清空后留一行「日志已清空」带时间戳，
                    // 方便对照排查时段。
                    LCAutoRefreshLog.clear()
                    reload()
                } label: {
                    Image(systemName: "trash")
                }
                .accessibilityLabel("lc.autoRefresh.logClear".loc)
                Button {
                    UIPasteboard.general.string = fullText
                } label: {
                    Image(systemName: "doc.on.doc")
                }
                .accessibilityLabel("lc.autoRefresh.logCopy".loc)
            }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        let content = (try? String(contentsOf: LCAutoRefreshLog.fileURL, encoding: .utf8)) ?? ""
        fullText = content
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        totalLines = lines.count
        displayText = lines.suffix(Self.displayLineLimit).joined(separator: "\n")
    }
}

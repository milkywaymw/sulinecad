#!/usr/bin/env ruby
# frozen_string_literal: true

# 把历史「纠正报告」导入成可回放的案例（纯数据，不需要 SketchUp）。
#
#   ruby tools/import_corrections.rb                 # 只体检，不写盘
#   ruby tools/import_corrections.rb --apply         # 写入案例库
#   ruby tools/import_corrections.rb --force --apply # 连方向不可信的老报告也导入
#   ruby tools/import_corrections.rb --cases other.json report.json ...
#
# 默认目录是设置里的 cache_dir（纠正报告就写在那里）。
# 同一签名有多份报告时，优先取最新、方向可信、模板可回放的那一份。

require 'json'
require_relative '../lib/settings'
require_relative '../lib/debug_log'
require_relative '../lib/case_library'

module Sulinecad
  module ImportCorrections
    class << self
      def run(argv)
        options = parse(argv)
        reports = collect(options[:paths])
        if reports.empty?
          warn "没有找到纠正报告（*.json）：#{options[:paths].join(', ')}"
          return 1
        end

        CaseLibrary.path = options[:cases] if options[:cases]

        rows = reports.map { |report| inspect_report(report, options) }
        chosen = choose(rows)

        print_table(rows, chosen, options)
        return 0 unless options[:apply]

        apply(chosen, options)
      end

      private

      def parse(argv)
        options = { paths: [], apply: false, force: false, cases: nil }
        expect_cases = false
        argv.each do |arg|
          case arg
          when '--apply' then options[:apply] = true
          when '--force' then options[:force] = true
          when '--cases' then expect_cases = true
          else
            if expect_cases
              options[:cases] = arg
              expect_cases = false
            else
              options[:paths] << arg
            end
          end
        end
        options[:paths] = [Settings.cache_dir] if options[:paths].empty?
        options
      end

      def collect(paths)
        files = paths.flat_map do |raw|
          path = raw.to_s.tr('\\', '/')
          if File.directory?(path)
            Dir.glob(File.join(path, 'sulinecad_correction_*.json'))
          elsif File.file?(path)
            [path]
          else
            []
          end
        end
        files.uniq.sort.filter_map do |file|
          data = JSON.parse(File.read(file, encoding: 'UTF-8'))
          next unless data.is_a?(Hash) && data['cabinets'].is_a?(Hash)

          data['__file'] = File.basename(file)
          data['__mtime'] = File.mtime(file)
          data
        rescue StandardError => e
          warn "跳过 #{File.basename(file)}：#{e.message}"
          nil
        end
      end

      def inspect_report(report, options)
        status = CaseLibrary.report_import_status(report)
        record = begin
          CaseLibrary.save_from_report(report, persist: false)
        rescue StandardError => e
          warn "预览 #{report['__file']} 失败：#{e.message}"
          nil
        end
        diff = record && CaseLibrary.template_replay_diff(record)
        status.merge(
          report: report,
          file: report['__file'].to_s,
          exported_at: report['exported_at'].to_s,
          mtime: report['__mtime'],
          version: report['version'].to_s,
          template: !record.nil? && record['template'].is_a?(Hash),
          replay: diff,
          usable: status[:trusted] || options[:force]
        )
      end

      # 每个签名只保留一份：方向可信优先，其次模板能回放，再按导出时间取最新。
      def choose(rows)
        rows.group_by { |row| row[:signature] }.filter_map do |_signature, group|
          usable = group.select { |row| row[:usable] }
          next if usable.empty?

          usable.max_by { |row| [row[:trusted] ? 1 : 0, row[:replay] && row[:replay]['ok'] ? 1 : 0,
                                 row[:exported_at], row[:mtime]] }
        end
      end

      def print_table(rows, chosen, options)
        puts "模式：#{options[:apply] ? '写入' : '只体检（加 --apply 才会写盘）'}"
        puts
        puts format('%-32s %-24s %-3s %-6s %-4s %-6s %s',
                    '报告', '源线框', '板', '方向', '模板', '回放', '状态')
        rows.sort_by { |row| [row[:source].to_s, row[:exported_at]] }.each do |row|
          puts format('%-32s %-24s %-3d %-6s %-4s %-6s %s',
                      truncate(row[:file], 32), truncate(row[:source], 24), row[:boards],
                      row[:direction].to_s.empty? ? '-' : row[:direction],
                      row[:template] ? '是' : '否', replay_text(row),
                      status_text(row, chosen))
        end
        puts
        puts "共 #{rows.length} 份报告，选中 #{chosen.length} 个签名。"
      end

      def apply(chosen, options)
        written = 0
        chosen.each do |row|
          record = CaseLibrary.save_from_report(
            row[:report],
            notes: "导入自 #{row[:file]}（#{row[:direction].to_s.empty? ? '方向未记录' : row[:direction]}）",
            persist: true
          )
          next if record.nil?

          written += 1
          diff = CaseLibrary.template_replay_diff(record)
          replay = if diff.nil?
                     '无模板'
                   elsif diff['ok']
                     '回放一致'
                   else
                     "回放差异 #{diff['missing'].length}/#{diff['extra'].length}"
                   end
          puts "写入案例 #{record['id']}：#{record['source_name']} #{record['boards'].length} 块 / #{replay}"
        end
        puts
        puts "完成：写入 #{written} 条案例到 #{CaseLibrary.path}"
        0
      end

      def replay_text(row)
        diff = row[:replay]
        return '-' if diff.nil?

        diff['ok'] ? 'OK' : "#{diff['missing'].length}/#{diff['extra'].length}"
      end

      def status_text(row, chosen)
        return '方向不可信' unless row[:usable]
        return '选中' if chosen.any? { |item| item[:file] == row[:file] }

        '已有更新'
      end

      def truncate(text, width)
        value = text.to_s
        return value if value.length <= width

        "#{value[0, width - 1]}…"
      end
    end
  end
end

exit Sulinecad::ImportCorrections.run(ARGV) if $PROGRAM_NAME == __FILE__

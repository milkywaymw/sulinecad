# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'fileutils'

module Sulinecad
  module Settings
    MM_PER_INCH = 25.4

    DEFAULTS = {
      'depth_mm' => 350.0,
      # 落位后深度输入框的默认值：上次确认的深度；nil 表示用 depth_mm。
      'last_depth_mm' => nil,
      'board_thickness_mm' => 18.0,
      'name_prefix' => '柜体-',
      'keep_source_lines' => true,
      'ignore_inner_loops' => true,
      'use_cases' => true,
      'auto_reload' => true,
      'min_dimension_mm' => 100.0,
      'min_area_m2' => 0.05,
      'tolerance_mm' => 0.025,
      'back_side' => 'min_y',
      'thin_panel_material' => '浅灰',
      'body_material' => 'default',
      # 材质等于该名称的板件判定为柜门；留空表示关闭判定。
      'door_material' => '浅灰',
      # CAD 里同一位置重复画的闭合矩形当作门/抽屉面；关闭后只按开间推断门板。
      'door_from_duplicate_lines' => true,
      # 同层横板被竖隔板切成两段时合并为一块连续板；并排多柜同高度搁板
      # 不该连成一块时设为 false。
      'merge_continuous_shelves' => true,
      # M3-1：让生成端读取结构图的拼接结论（侧板拼接 / 顶板分段）。
      # 默认关闭；打开后也只接管能定位到拼接边的板件，其它仍走原规则。
      'use_structural_graph' => false,
      # M3-2：结构图参与承托板判断（目前是空间边界证据 + 壁龛顶面）。
      # 仅在 use_structural_graph 打开时生效；设为 false 可单独关闭这一项。
      'structural_support_boards' => true,
      'cache_dir' => ''
    }.freeze

    def self.path
      File.expand_path('../sulinecad_settings.json', __dir__)
    end

    # 缓存根目录：粘贴的 DWG、纠正报告、调试日志都写在这里。
    # 留空（默认）表示系统临时目录；支持 ~ 与 %VAR% / $VAR 环境变量。
    # 目录不存在时自动创建；创建失败则回退到系统临时目录。
    def self.cache_dir
      raw = load['cache_dir'].to_s.strip
      return Dir.tmpdir if raw.empty?

      expanded = raw.gsub(/%([A-Za-z_][A-Za-z0-9_]*)%|\$([A-Za-z_][A-Za-z0-9_]*)/) do
        ENV[Regexp.last_match(1) || Regexp.last_match(2)].to_s
      end
      expanded = File.expand_path(expanded)
      FileUtils.mkdir_p(expanded)
      expanded
    rescue StandardError
      Dir.tmpdir
    end

    def self.load
      data = DEFAULTS.dup
      if File.exist?(path)
        begin
          stored = JSON.parse(File.read(path, encoding: 'UTF-8'))
          # 旧版本可能把面板里没有的字段写成 null；视为未设置，回退默认值。
          stored.each { |key, value| data[key] = value if DEFAULTS.key?(key) && !value.nil? }
        rescue StandardError => e
          warn "Sulinecad: 读取设置失败 (#{e.message})，使用默认值"
        end
      end
      data
    end

    # 设置面板只提交它展示的字段。先与当前设置合并，未提交的字段保持原值，
    # 否则 tolerance_mm / back_side 这类面板里没有的字段会被写成 nil，导致
    # LoopFinder 容差变成 0、T 型交点无法切分、闭合面识别错误。
    def self.save(hash)
      merged = load.merge(hash.is_a?(Hash) ? hash : {})
      clean = DEFAULTS.keys.each_with_object({}) { |key, out| out[key] = merged[key] }
      File.write(path, JSON.pretty_generate(clean), encoding: 'UTF-8')
      clean
    end
  end
end

# frozen_string_literal: true

# 一次性跑完 107 个真实来源的承托板调研，把结果写到临时文件。
# 控制台执行：
#   load 'D:/3/program/sulinecad/tools/run_probe_all.rb'
# 然后读取 ENV['TEMP']/sulinecad_enclosure_probe.json（MCP 超时也不影响写文件）。

require 'json'
load File.expand_path('enclosure_support_probe.rb', __dir__)

module Sulinecad
  module RunProbeAll
    def self.run
      model = Sketchup.active_model
      all = EnclosureSupportProbe.run(model, {}, from: 0, to: 106)
      path = File.join(ENV['TEMP'] || Dir.tmpdir, 'sulinecad_enclosure_probe.json')
      File.write(path, JSON.pretty_generate(all))
      { 'path' => path, 'candidate_count' => all['candidate_count'],
        'gap_count' => all['gap_count'], 'veto_count' => all['veto_count'],
        'errors' => all['errors'].length }
    end
  end
end

$su_probe_all_result = Sulinecad::RunProbeAll.run

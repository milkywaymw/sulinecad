# frozen_string_literal: true

require_relative 'settings'

module Sulinecad
  # 板件语义判定。
  #
  # 目前只有一条规则：材质等于 `door_material`（默认「浅灰」）的板件判定为柜门。
  # 这是用户图纸里的既有约定 —— 门板统一刷浅灰，结构板用默认材质。
  #
  # 插件只做「这块板是不是门」的分类，不猜测「哪里该有门、该有几扇门」。
  # 因此对插件自己生成的柜体、对用户手工画的其他柜体，用的是同一套判定。
  module BoardSemantics
    DOOR = '门板'
    BODY = '结构板'

    class << self
      # 门板材质名。留空表示关闭判定（任何板件都不算门）。
      def door_material(settings = nil)
        settings ||= Settings.load
        settings['door_material'].to_s.strip
      end

      # 板件哈希（CaseLibrary.boards_from_entity 的产物）是否为门。
      def door_board?(board, settings = nil)
        return false unless board.is_a?(Hash)

        door_name?(board['material'], settings)
      end

      # SketchUp Group 是否为门（直接读组自身材质名）。
      def door_group?(group, settings = nil)
        material = group.respond_to?(:material) ? group.material : nil
        door_name?(material ? material.name.to_s : '', settings)
      end

      # 材质名判定：与门板材质完全一致才算门。
      def door_name?(material_name, settings = nil)
        target = door_material(settings)
        return false if target.empty?

        material_name.to_s.strip == target
      end

      # 统一分类标签：'门板' / '结构板'。
      def kind(material_name, settings = nil)
        door_name?(material_name, settings) ? DOOR : BODY
      end

      def kind_of(board, settings = nil)
        kind(board.is_a?(Hash) ? board['material'] : '', settings)
      end

      # 统计一批板件里的门板数量。
      def door_count(boards, settings = nil)
        boards.count { |board| door_board?(board, settings) }
      end
    end
  end
end

# frozen_string_literal: true

require 'json'
require 'cgi'

module Sulinecad
  # 板件关系编辑器：选中一个（由案例恢复或人工纠正的）柜体，
  # 把板件的绝对坐标改成关系表达式，并实时预览参数变化后的结果。
  module BoardRelationsDialog
    FACES = Sulinecad::BoardRelations::FACES

    def self.show
      model = Sketchup.active_model
      return '请先打开模型。' if model.nil?
      cabinet = model.selection.to_a.find { |entity| cabinet?(entity) }
      return '请先选中一个柜体（案例恢复的或人工纠正的）。' unless cabinet

      boards = Sulinecad::CaseLibrary.boards_from_entity(cabinet)
      return '选中的柜体没有板件。' if boards.empty?

      # 优先按柜体上的稳定 case_id 定位；人工纠正的柜体没有该属性时才回退几何匹配。
      case_id = cabinet.respond_to?(:get_attribute) ? cabinet.get_attribute('Sulinecad', 'case_id') : nil
      case_data = case_id ? Sulinecad::CaseLibrary.load['cases'].find { |c| c['id'] == case_id.to_i } : nil
      case_data ||= Sulinecad::CaseLibrary.find_case_by_boards(boards)
      return '该柜体尚未保存为案例：请先同时选中源线框和该柜体执行「保存为案例」。' unless case_data

      # 必须用案例原始板件（带稳定 ID），不能用当前柜体板件：
      # 禁用板件重新生成后当前柜体会少一块、编号重排，按它拾取会指向另一块板。
      normalized = Sulinecad::CaseLibrary.boards_with_ids(case_data)
      relations = case_data['relations'] || Sulinecad::BoardRelations.default_relations(normalized)

      @dialog = open_dialog(case_data, relations, normalized, cabinet)
      @dialog
    end

    # 新建并打开面板。@dialog 保持引用，避免窗口被 GC 关闭。
    def self.open_dialog(case_data, relations, normalized, cabinet = nil)
      dialog = UI::HtmlDialog.new(
        dialog_title: 'Sulinecad 板件关系编辑器',
        preferences_key: 'SulinecadBoardRelations',
        width: 1080, height: 720, center: true, resizable: true
      )
      register_callbacks(dialog, case_data, relations, normalized, cabinet)
      dialog.set_html(html(case_data, relations, normalized))
      dialog.show
      dialog
    end

    # SketchUp 在 close 时会清空面板回调，所以每次重建面板都要重新注册。
    def self.register_callbacks(dialog, case_data, relations, normalized, cabinet = nil)
      dialog.add_action_callback('save_relations') do |_context, payload|
        begin
          Sulinecad::CaseLibrary.update_relations(case_data['id'], JSON.parse(payload))
          dialog.close
          UI.messagebox('板件关系已保存。重新生成该线框即可看到效果。')
        rescue StandardError => e
          UI.messagebox("保存失败：#{e.message}")
        end
      end

      dialog.add_action_callback('cancel') { |_context| dialog.close }

      # 从模型点选板件面：收下面板当前状态，关闭面板并启动拾取工具；
      # 拾取完成/取消后重建面板。2024 没有 hide，且 close 会清空回调。
      dialog.add_action_callback('pick_face') do |_context, index, face_name, payload|
        pending = relations
        begin
          pending = JSON.parse(payload)
          dialog.close
          tool = Sulinecad::PickFaceTool.new(
            normalized,
            lambda do |expression|
              rule = pending['boards'][index.to_i]
              rule['faces'][face_name] = expression if rule
              @dialog = open_dialog(case_data, pending, normalized, cabinet)
            end,
            lambda do
              @dialog = open_dialog(case_data, pending, normalized, cabinet)
            end,
            # 限定只在当前柜体里拾取，避免点到旁边柜体的同 ID 板件。
            cabinet
          )
          Sketchup.active_model.select_tool(tool)
        rescue StandardError => e
          UI.messagebox("拾取失败：#{e.message}")
          @dialog = open_dialog(case_data, pending, normalized, cabinet)
        end
      end
    end

    def self.html(case_data, relations, base_boards = [])
      # 统一用稳定 ID：旧案例可能没有 board_id，按原始顺序补齐，
      # 避免预览按列表顺序、生成按 index 而指向不同板件。
      relations = JSON.parse(JSON.generate(relations))
      (relations['boards'] || []).each_with_index do |rule, i|
        rule['board_id'] = (rule['board_id'] || i).to_i
      end
      base_boards = base_boards.each_with_index.map do |board, i|
        board.merge('board_id' => (board['board_id'] || i).to_i)
      end
      params = relations['params'] || {}
      x_breakpoints = Array(params['x_breakpoints'])
      z_breakpoints = Array(params['z_breakpoints'])
      param_inputs = {
        'width' => '柜宽', 'depth' => '柜深', 'height' => '柜高',
        'thickness' => '板厚', 'left_side' => '左侧板宽', 'right_side' => '右侧板宽',
        'bottom_z' => '底板下沿Z', 'top_underside' => '顶横板下沿Z'
      }.map do |key, label|
        %Q{<label>#{label}<input id="p_#{key}" type="number" step="0.1" value="#{params[key]}"></label>}
      end.join
      <<~HTML
        <!DOCTYPE html>
        <html lang="zh-CN">
        <head>
          <meta charset="utf-8">
          <style>
            body { font-family: "Microsoft YaHei", sans-serif; font-size: 12px; padding: 14px; color: #333; margin: 0; }
            h3 { margin: 0 0 6px; font-size: 15px; }
            .hint { color: #888; font-size: 11px; margin-bottom: 10px; line-height: 1.6; }
            .params { display: flex; flex-wrap: wrap; gap: 8px; margin-bottom: 12px; }
            .params label { display: flex; flex-direction: column; font-size: 11px; color: #555; }
            .params input { width: 80px; padding: 3px 4px; }
            table { border-collapse: collapse; width: 100%; margin-bottom: 12px; }
            th, td { border: 1px solid #ddd; padding: 3px 4px; text-align: center; }
            th { background: #f5f5f5; }
            td.name { text-align: left; min-width: 70px; }
            input.expr { width: 92px; padding: 2px; font-family: Consolas, monospace; }
            button.pick { padding: 1px 4px; font-size: 10px; margin-left: 2px; }
            input.num { width: 52px; }
            .buttons { display: flex; justify-content: flex-end; gap: 8px; }
            button { padding: 6px 18px; cursor: pointer; }
            .disabled { opacity: 0.45; }
            #preview th { background: #eef5ff; }
          </style>
        </head>
        <body>
          <h3>板件关系编辑器 — 案例 #{case_data['id']}（#{CGI.escapeHTML(case_data['source_name'].to_s)}）</h3>
          <div class="hint">
            每个面可填 <code>fixed(268)</code> 固定值，或锚点名如 <code>left_inner</code>、
            <code>right_inner</code>、<code>back_front</code>、<code>top_underside</code>、
            <code>bottom_top</code>、<code>left/right/front/back/floor/top/t</code>；
            源线框断点锚点 <code>wx0..wxN</code>（宽）、<code>wz0..wzN</code>（高）会随新线框自动重算，
            这是同柜型跨尺寸复用的关键。
            偏移写法 <code>+1t</code>（一个板厚）、<code>-6</code>（6mm）。
            改参数后下方预览实时更新。勾选「用」列可禁用该板件。
            每个面旁的「拾」按钮可在模型里点选参考面，自动生成 <code>b{板件ID}_{face}</code> 锚点；
            板件 ID 是案例里的稳定编号，禁用其他板件重新生成后也不会变。
          </div>
          <div class="params">#{param_inputs}</div>
          <table>
            <thead><tr><th>用</th><th>#</th><th>板件</th>
              <th>x0</th><th>x1</th><th>y0</th><th>y1</th><th>z0</th><th>z1</th></tr></thead>
            <tbody id="boardRows"></tbody>
          </table>
          <h3>预览（参数变化后的板件坐标 mm）</h3>
          <table id="preview">
            <thead><tr><th>#</th><th>板件</th>
              <th>x0</th><th>x1</th><th>y0</th><th>y1</th><th>z0</th><th>z1</th></tr></thead>
            <tbody id="previewRows"></tbody>
          </table>
          <div class="buttons">
            <button onclick="sketchup.cancel()">取消</button>
            <button onclick="save()">保存关系</button>
          </div>
          <script>
            var relations = #{JSON.generate(relations)};
            var baseBoards = #{JSON.generate(base_boards)};
            var xBreakpoints = #{JSON.generate(x_breakpoints)};
            var zBreakpoints = #{JSON.generate(z_breakpoints)};
            var faces = ['x0', 'x1', 'y0', 'y1', 'z0', 'z1'];

            function params() {
              var q = function (id) { return document.getElementById(id); };
              return {
                width: parseFloat(q('p_width').value),
                depth: parseFloat(q('p_depth').value),
                height: parseFloat(q('p_height').value),
                thickness: parseFloat(q('p_thickness').value),
                left_side: parseFloat(q('p_left_side').value),
                right_side: parseFloat(q('p_right_side').value),
                bottom_z: parseFloat(q('p_bottom_z').value),
                top_underside: parseFloat(q('p_top_underside').value),
                x_breakpoints: xBreakpoints,
                z_breakpoints: zBreakpoints
              };
            }

            function anchors(p) {
              var a = {
                left: 0, right: p.width, width: p.width, front: 0, back: p.depth,
                left_inner: p.left_side, right_inner: p.width - p.right_side,
                back_front: p.depth - p.thickness, floor: 0, top: p.height,
                height: p.height,
                bottom_top: p.bottom_z + p.thickness,
                top_underside: p.top_underside, t: p.thickness
              };
              (p.x_breakpoints || []).forEach(function (v, i) { a['wx' + i] = v; });
              (p.z_breakpoints || []).forEach(function (v, i) { a['wz' + i] = v; });
              baseBoards.forEach(function (board) {
                var id = board.board_id;
                faces.forEach(function (f) { a['b' + id + '_' + f] = board[f]; });
              });
              return a;
            }

            function evaluate(expr, a, t) {
              expr = String(expr).trim();
              var m = expr.match(/^fixed\(([-+]?\d+(?:\.\d+)?)\)$/);
              if (m) return parseFloat(m[1]);
              m = expr.match(/^([a-z_][a-z0-9_]*)(?:\s*([+-])\s*(\d+(?:\.\d+)?)(t|mm)?)?$/);
              if (!m || a[m[1]] === undefined) return null;
              var v = a[m[1]];
              if (m[2]) {
                var d = parseFloat(m[3]);
                if (m[4] === 't') d *= t;
                v = m[2] === '+' ? v + d : v - d;
              }
              return v;
            }

            function escapeHtml(s) {
              return String(s).replace(/[&<>"']/g, function (c) {
                return {'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c];
              });
            }

            function renderEditor() {
              var html = '';
              relations.boards.forEach(function (rule, i) {
                html += '<tr' + (rule.disabled ? ' class="disabled"' : '') + '>';
                html += '<td><input type="checkbox" class="dis" data-i="' + i + '"' +
                        (rule.disabled ? ' checked' : '') + '></td>';
                html += '<td>' + rule.board_id + '</td><td class="name">' + escapeHtml(rule.name) + '</td>';
                faces.forEach(function (f) {
                  html += '<td><input class="expr" data-i="' + i + '" data-f="' + f +
                          '" value="' + escapeHtml(rule.faces[f]) + '">' +
                          '<button class="pick" onclick="pick(' + i + ',\\'' + f +
                          '\\')">拾</button></td>';
                });
                html += '</tr>';
              });
              document.getElementById('boardRows').innerHTML = html;

              Array.prototype.forEach.call(document.querySelectorAll('input.expr'), function (el) {
                el.addEventListener('input', function () {
                  relations.boards[+el.dataset.i].faces[el.dataset.f] = el.value;
                  renderPreview();
                });
              });
              Array.prototype.forEach.call(document.querySelectorAll('input.dis'), function (el) {
                el.addEventListener('change', function () {
                  relations.boards[+el.dataset.i].disabled = el.checked;
                  el.parentNode.parentNode.className = el.checked ? 'disabled' : '';
                  renderPreview();
                });
              });
              Array.prototype.forEach.call(document.querySelectorAll('.params input'), function (el) {
                el.addEventListener('input', renderPreview);
              });
            }

            function renderPreview() {
              var p = params(), a = anchors(p), html = '';
              relations.boards.forEach(function (rule, i) {
                if (rule.disabled) return;
                html += '<tr><td>' + rule.board_id + '</td><td class="name">' + escapeHtml(rule.name) + '</td>';
                faces.forEach(function (f) {
                  var v = evaluate(rule.faces[f], a, p.thickness);
                  html += '<td>' + (v === null ? '?' : v.toFixed(1)) + '</td>';
                });
                html += '</tr>';
              });
              document.getElementById('previewRows').innerHTML = html;
            }

            function pick(i, f) {
              window.sketchup.pick_face(i, f, JSON.stringify(relations));
            }

            function save() {
              var payload = {
                params: params(),
                boards: relations.boards.map(function (rule, i) {
                  var facesObj = {};
                  faces.forEach(function (f) { facesObj[f] = rule.faces[f]; });
                  return { index: i, board_id: rule.board_id, name: rule.name,
                           disabled: !!rule.disabled, faces: facesObj };
                })
              };
              window.sketchup.save_relations(JSON.stringify(payload));
            }

            renderEditor();
            renderPreview();
          </script>
        </body>
        </html>
      HTML
    end

    def self.cabinet?(entity)
      return false unless entity.respond_to?(:definition) || entity.is_a?(Sketchup::Group)
      definition = entity.respond_to?(:definition) ? entity.definition : entity
      definition.entities.grep(Sketchup::Group).any?
    end
  end
end

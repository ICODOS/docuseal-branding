# frozen_string_literal: true

# ICODOS — MCP tool: one template in full, or templates by name.
#
# Overlay repo: https://github.com/ICODOS/docuseal-branding
# Mounted read-only at /app/app/controllers/mcp/icodos_get_template_controller.rb
#
# Read only. What an agent needs to check a template before
# icodos_send_contract, and what upstream's load_template and
# search_templates leave out: where the template came from (the create tool,
# a copy, or the web interface) and whether the send tool accepts it, its
# folders, page count, the edit_url for the visual check, and every field's
# position. Before this tool the visual check of a template made in an
# earlier session needed a hand-built editor address, and nothing told an
# agent that a template found by name was a copy (first real mandatory
# internship, 19 December 2026). Upstream's two tools stay as they are:
# overriding them would be one more file to recheck on every version bump.
module Mcp
  class IcodosGetTemplateController < McpBaseController
    SCHEMA = {
      name: 'icodos_get_template',
      title: 'ICODOS Template Details',
      description: 'Read only. Give template_id for one template in full, to check it before ' \
                   'icodos_send_contract: origin (create_tool, copy, or other: made in the web interface or the ' \
                   'API) and whether the send tool accepts it (sendable, and why not), created_at, DocuSeal ' \
                   'folder, filing folder, source file, roles in signing order, page count, edit_url for the ' \
                   'visual check, every field with its role, type and position (page zero-based; x, y, w, h as ' \
                   'fractions of the page, origin top-left, exactly as icodos_create_contract_template takes ' \
                   'them), and its latest submissions. Or give q for the templates whose name contains it, newest ' \
                   'first, each with id, name, created_at, folder, origin and archived.',
      inputSchema: {
        type: 'object',
        properties: {
          template_id: { type: 'integer', description: 'One template in full' },
          q: { type: 'string', description: 'Instead of template_id: part of a template name' },
          include_archived: { type: 'boolean', description: 'With q: archived templates too. Default false' },
          limit: { type: 'integer', description: 'With q: at most this many, 1 to 50, default 10' }
        }
      },
      annotations: {
        readOnlyHint: true,
        destructiveHint: false,
        idempotentHint: true,
        openWorldHint: false
      }
    }.freeze

    MAX_LIMIT = 50
    MAX_QUERY = 200
    LATEST_SUBMISSIONS = 5

    include ::IcodosToolErrors

    InvalidArguments = ::IcodosToolErrors::ToolError

    def call
      id = mcp_params['template_id']
      query = mcp_params['q']

      if id.nil? == query.nil?
        authorize!(:read, Template)

        raise InvalidArguments, 'give either template_id or q, not both and not neither'
      end

      id.nil? ? search(query) : show(id)
    end

    private

    # rubocop:disable Metrics
    def show(id)
      template = Template.accessible_by(current_ability).find(id)

      authorize!(:read, template)
      ensure_enabled!

      roles = Array.wrap(template.submitters)
      role_names = roles.to_h { |r| [r['uuid'], r['name']] }
      documents = template.documents.to_a
      doc_names = documents.to_h { |d| [d.uuid, FilenameUtils.basename(d.blob.filename.to_s)] }
      doc_pages = documents.to_h { |d| [d.uuid, page_count(d)] }
      origin, copy_of = origin(template)
      problems = not_sendable_because(template, origin)
      prefs = template.preferences.to_h
      submissions = Submission.where(account_id: current_user.account_id, template_id: template.id)

      render_tool_result({
        id: template.id,
        name: template.name,
        origin: origin,
        copy_of_template: copy_of,
        sendable: problems.empty?,
        not_sendable_because: problems.presence,
        archived_at: IcodosWorkflow.iso(template.archived_at),
        created_at: IcodosWorkflow.iso(template.created_at),
        created_by: template.author&.email,
        folder: template.folder&.name,
        filing_folder: prefs[Mcp::IcodosSendContractController::FILING_FOLDER_KEY],
        source_path: prefs[Mcp::IcodosSendContractController::SOURCE_PATH_KEY],
        reusable: IcodosWorkflow.reusable?(template) || nil,
        roles: roles.map { |r| r['name'] },
        documents: documents.map { |d| { name: doc_names[d.uuid], pages: doc_pages[d.uuid] } },
        pages: (doc_pages.values.sum if doc_pages.values.all?),
        edit_url: edit_template_url(template),
        fields: Array.wrap(template.fields).map do |f|
          {
            name: f['name'],
            type: f['type'],
            role: role_names[f['submitter_uuid']],
            required: f['required'],
            format: f.dig('preferences', 'format'),
            areas: Array.wrap(f['areas']).map do |a|
              { page: a['page'], x: a['x']&.to_f&.round(4), y: a['y']&.to_f&.round(4),
                w: a['w']&.to_f&.round(4), h: a['h']&.to_f&.round(4),
                document: (doc_names[a['attachment_uuid']] if documents.length > 1) }.compact
            end
          }.compact
        end,
        submissions: {
          count: submissions.count,
          latest: submissions.order(id: :desc).limit(LATEST_SUBMISSIONS).map do |s|
            { submission_id: s.id, status: IcodosWorkflow::View.status(s), created_at: IcodosWorkflow.iso(s.created_at) }
          end
        }
      }.compact)
    end
    # rubocop:enable Metrics

    def search(query)
      authorize!(:read, Template)
      ensure_enabled!

      text = query.to_s.strip

      raise InvalidArguments, 'q must not be empty' if text.empty?
      raise InvalidArguments, "q is longer than #{MAX_QUERY} characters" if text.length > MAX_QUERY

      include_archived = mcp_params['include_archived']

      unless [nil, true, false].include?(include_archived)
        raise InvalidArguments, 'include_archived must be the boolean true or false'
      end

      limit = mcp_params['limit'].nil? ? 10 : mcp_params['limit'].to_i

      raise InvalidArguments, "limit must be between 1 and #{MAX_LIMIT}" unless limit.between?(1, MAX_LIMIT)

      scope = Template.accessible_by(current_ability).where(account_id: current_user.account_id)
      scope = scope.where(archived_at: nil) unless include_archived == true
      scope = scope.where('templates.name ILIKE ?', "%#{Template.sanitize_sql_like(text)}%")

      render_tool_result(
        scope.order(created_at: :desc, id: :desc).limit(limit).includes(:folder).map do |t|
          origin, copy_of = origin(t)

          { id: t.id, name: t.name, created_at: IcodosWorkflow.iso(t.created_at), folder: t.folder&.name,
            origin: origin, copy_of_template: copy_of, archived: t.archived_at? }.compact
        end
      )
    end

    def ensure_enabled!
      return if IcodosGraph.enabled?

      raise InvalidArguments.new('the contract tools are not enabled on this instance', code: 'disabled')
    end

    # The same rule as icodos_send_contract#ensure_original_contract_template!.
    def origin(template)
      return ['other', nil] if template.external_id != Icodos::FilingHookController::MARKER

      copy_of = Icodos::FilingHookController::Filing.copy_of(template)

      copy_of ? ['copy', copy_of] : ['create_tool', nil]
    end

    # What icodos_send_contract refuses before it looks at the call's
    # arguments. The fixed-term check is not repeated here: it depends on
    # the call (fixed_term, mandatory_internship) and the preview reports it.
    def not_sendable_because(template, origin)
      problems = []
      problems << 'archived' if template.archived_at?
      problems << 'not made by icodos_create_contract_template' if origin == 'other'
      problems << 'a copy of another template' if origin == 'copy'
      problems << 'no fields' if template.fields.blank?
      problems << 'template variables are not supported' if template.variables_schema.present?

      first = Array.wrap(template.submitters).first.to_h
      signs = Array.wrap(template.fields).any? do |f|
        f['submitter_uuid'] == first['uuid'] && f['type'] == 'signature'
      end
      problems << "the first role (#{first['name']}) has no signature field" if first.any? && !signs

      problems
    end

    # From the document's metadata, as upstream records it when the file is
    # processed; read from the file only when that is missing.
    def page_count(document)
      count = document.metadata.to_h.dig('pdf', 'number_of_pages').to_i

      return count if count.positive?

      Pdfium::Document.open_bytes(document.blob.download, &:page_count)
    rescue StandardError
      nil
    end
  end
end

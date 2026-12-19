# encoding: utf-8
# frozen_string_literal: true

# ICODOS Phase E — offline self-test for the guards of icodos_send_contract.
#
# Runs without Rails, network or credentials, with any Ruby from 2.6:
#
#   ruby contracts/send_selftest.rb
#
# Covers what can be decided without a database: the preview token (binding,
# expiry, tampering, another user), the fixed-term pattern (plan step 4.4)
# against the document names this instance actually uses, and the scrubbing
# of caller-supplied text in the note to the first signer. The request-level
# behaviour is tested on the scratch stack (ops/staging/t3_tests.py).

require 'json'
require 'openssl'
require 'securerandom'

module Mcp
  class McpBaseController; end
end

# Stand-in for the structured tool errors defined in zz_icodos_contracts.rb,
# which needs Rails. Only the error class matters here.
module IcodosToolErrors
  class ToolError < StandardError
    attr_reader :code

    def initialize(message = nil, code: 'invalid_arguments', retryable: false, hint: nil, details: nil)
      super(message)
      @code = code
      @retryable = retryable
      @hint = hint
      @details = details
    end
  end

  def self.included(_base); end
end

require_relative 'send_contract_controller'

C = Mcp::IcodosSendContractController
T = C::PreviewToken
FAILS = []

def check(label, ok, detail = '')
  puts format('  %-52s %s  %s', label, ok ? 'ok  ' : 'FAIL', detail)
  FAILS << label unless ok
end

puts 'preview token'

key = SecureRandom.random_bytes(32)
content = { 'template_id' => 7, 'signers' => [%w[Employer A a@icodos.com], %w[Employee B b@example.org]],
            'filing_folder' => 'X/Y', 'expire_at' => nil, 'email_code' => true,
            'emails' => [['Employer', 'S', "Body\n\nnote"], ['Employee', 'S', 'Body']] }
digest = T.digest(content)
reordered = content.to_a.reverse.to_h
now = 1_800_000_000
token = T.issue(key, 1, digest, now: now)

check 'digest ignores key order', T.digest(reordered) == digest
check 'format', token.match?(T::FORMAT), token[0, 20]
check 'same arguments, same user: ok', T.verify(token, key, 1, digest, now: now + 60)[:status] == :ok
check 'nonce returned', T.verify(token, key, 1, digest, now: now)[:nonce] == token.split('.')[2]
check 'valid at 15 minutes', T.verify(token, key, 1, digest, now: now + 900)[:status] == :ok
check 'expired after 15 minutes', T.verify(token, key, 1, digest, now: now + 901)[:status] == :expired

changed = Marshal.load(Marshal.dump(content))
changed['signers'][1][2] = 'attacker@example.net'
check 'second signer address changed: mismatch', T.verify(token, key, 1, T.digest(changed), now: now)[:status] == :mismatch

changed = Marshal.load(Marshal.dump(content))
changed['emails'][1][2] = 'Body with a link'
check 'message changed: mismatch', T.verify(token, key, 1, T.digest(changed), now: now)[:status] == :mismatch

changed = Marshal.load(Marshal.dump(content))
changed['email_code'] = false
check 'email code switched off: mismatch', T.verify(token, key, 1, T.digest(changed), now: now)[:status] == :mismatch

check 'another user: mismatch', T.verify(token, key, 2, digest, now: now)[:status] == :mismatch
check 'another key: mismatch', T.verify(token, SecureRandom.random_bytes(32), 1, digest, now: now)[:status] == :mismatch

parts = token.split('.')
later = [parts[0], (parts[1].to_i + 3600).to_s, parts[2], parts[3]].join('.')
check 'expiry moved forward: mismatch', T.verify(later, key, 1, digest, now: now)[:status] == :mismatch
other_nonce = [parts[0], parts[1], SecureRandom.hex(16), parts[3]].join('.')
check 'nonce swapped: mismatch', T.verify(other_nonce, key, 1, digest, now: now)[:status] == :mismatch

%w[true 1 pv1 pv1.1.2.3].push('', nil, token.upcase, "#{token}x", token.sub('pv1', 'pv2')).each do |bad|
  check "malformed #{bad.inspect[0, 24]}", T.verify(bad, key, 1, digest, now: now)[:status] == :malformed
end

check 'secure_compare equal', T.secure_compare('abc', 'abc')
check 'secure_compare differs', !T.secure_compare('abc', 'abd')
check 'secure_compare length', !T.secure_compare('abc', 'abcd')

puts 'fixed-term pattern (4.4)'

[
  'Werkstudent / Working Student', 'Praktikant / Intern', 'Internship Contract', 'Thesis Contract Amendment',
  'Werkstudentenvertrag', 'Befristeter Arbeitsvertrag', 'Befristung', 'Fixed-term contract',
  'fixed term employment', 'Contract Extension', 'Verlängerung des Arbeitsvertrags', 'Verlaengerung',
  'Masterarbeit Vereinbarung', 'Abschlussarbeit', 'Praktikumsvertrag', 'Interns 2027',
  '20260727-Max Mustermann-Thesis Contract Amendment-v1.pdf', 'ends due to the time limitation'
].each do |name|
  check "refuses #{name.inspect}", name.unicode_normalize(:nfc).match?(C::FIXED_TERM_PATTERN)
end

[
  'Employer (ICODOS GmbH)', 'Arbeitnehmer / Employee', 'Supervisor', 'Employee', 'Mitarbeiter / Employee',
  'Monthly time declaration November 2026', 'Unbefristeter Arbeitsvertrag', 'unbefristet',
  'Amendment to Employment Contract, Erika Mustermann', 'Internal policy acknowledgement', 'International',
  'VSOP Agreement', 'Permanent contract', 'Chair of the Advisory Board', 'Signed Off Time Reporting Sheets',
  'Arbeitnehmerin / Employee (Participant)', 'Trabajadora / Employee'
].each do |name|
  check "passes #{name.inspect}", !name.unicode_normalize(:nfc).match?(C::FIXED_TERM_PATTERN)
end

puts 'mandatory internship (Pflichtpraktikum)'

mi = C::MandatoryInternship
# As PDFium reads a two-column LibreOffice contract: the citation broken over
# two lines, the English column elsewhere in the stream.
mandatory = "Pflichtpraktikumsvertrag //\r\n(3) Es handelt sich um ein Pflichtpraktikum, das der Praktikant nach " \
            "der Studien- und Prüfungsordnung absolvieren muss (§ 22 Abs.\r\n1 Satz 2 Nr. 1 MiLoG). Ein " \
            "freiwilliges Praktikum vereinbaren die Parteien nicht.\r\n(3) This is a mandatory internship"
voluntary = "Praktikumsvertrag // Internship Agreement\r\n(3) Es handelt sich um ein freiwilliges Praktikum " \
            "(§ 22 Abs. 1 Satz 2 Nr. 3 MiLoG). Ein Pflichtpraktikum ist es nicht."
check 'mandatory: both phrases found', mi.missing(mandatory).empty?
check 'voluntary (Nr. 3): the citation is missing', mi.missing(voluntary) == ['§ 22 Abs. 1 Satz 2 Nr. 1 MiLoG']
check 'neither phrase: both missing', mi.missing('Arbeitsvertrag, unbefristet').length == 2
check 'empty text (a scan): both missing', mi.missing('').length == 2 && mi.missing(nil).length == 2
check 'Nr. 2 does not pass for Nr. 1', !mi.missing('Pflichtpraktikum § 22 Abs. 1 Satz 2 Nr. 2 MiLoG').empty?
check 'Nr. 12 does not pass for Nr. 1', !mi.missing('Pflichtpraktikum § 22 Abs. 1 Satz 2 Nr. 12 MiLoG').empty?
check 'non-breaking spaces', mi.missing("Pflichtpraktikum §\u00A022\u00A0Abs.\u00A01 Satz\u00A02 Nr.\u00A01 MiLoG").empty?
check 'fl ligature', mi.missing("P\uFB02ichtpraktikum § 22 Abs. 1 Satz 2 Nr. 1 MiLoG").empty?
check 'hyphenated at a line end', mi.missing("Pflicht-\npraktikum § 22 Abs. 1 Satz 2 Nr. 1 MiLoG").empty?
check 'soft hyphen', mi.missing("Pflicht\u00ADpraktikum § 22 Abs. 1 Satz 2 Nr. 1 MiLoG").empty?
check 'case does not matter', mi.missing('PFLICHTPRAKTIKUM § 22 ABS. 1 SATZ 2 NR. 1 MILOG').empty?
check 'decomposed umlauts elsewhere do not matter', mi.missing("Pru\u0308fung #{mandatory}").empty?

word = ->(name, except) { mi.fixed_term_word(name, except_internship: except) }
['Praktikant / Intern', 'Internship Contract, Pascal Metz', '20261219-Pascal Metz-Internship Contract-vFinal.pdf',
 'Pflichtpraktikumsvertrag', 'Interns 2027'].each do |name|
  check "opt-in lets #{name.inspect[0, 40]} through", word.call(name, true).nil? && !word.call(name, false).nil?
end
{ 'Werkstudent / Working Student' => 'Werkstudent', 'Internship Thesis Contract' => 'Thesis',
  'Praktikum, befristet' => 'befrist', 'Verlängerung Pflichtpraktikum' => 'Verlängerung',
  'Intern contract extension' => 'extension', 'Fixed-term internship' => 'Fixed-term' }.each do |name, hit|
  check "opt-in still refuses #{name.inspect[0, 34]}", word.call(name, true) == hit, word.call(name, true).inspect
end
check 'without opt-in: first word as before', word.call('Internship Thesis Contract', false) == 'Internship'
check 'permanent contract: no word either way',
      word.call('Unbefristeter Arbeitsvertrag', false).nil? && word.call('Unbefristeter Arbeitsvertrag', true).nil?

noted = C.allocate
noted.instance_variable_set(:@mandatory_internship, true)
intern = [{ 'role' => 'Employer (ICODOS GmbH)', 'name' => 'A', 'email' => 'a@icodos.com' },
          { 'role' => 'Praktikant / Intern', 'name' => 'Jane Doe', 'email' => 'jane@example.org' }]
note = noted.send(:first_signer_note, intern, 'General/Signed Contracts/000099 Jane Doe', nil)
check 'note says mandatory internship when set', note.include?('Sent as a mandatory internship (Pflichtpraktikum)')
check 'note names the next signer before it',
      note.index('Praktikant / Intern: Jane Doe') < note.index('mandatory internship')
check 'note silent about it otherwise',
      !C.allocate.send(:first_signer_note, intern, 'X/Y', nil).include?('mandatory internship')
check 'preview block only when set',
      C.allocate.send(:mandatory_internship_preview) == {} &&
      noted.send(:mandatory_internship_preview)[:mandatory_internship][:found_in_document] == mi::PHRASES

puts 'note to the first signer'

ctl = C.allocate
check 'markdown link removed', !ctl.send(:plain, '[click](https://evil.example)').include?('](')
check 'url not auto-linked', !ctl.send(:plain, 'https://evil.example').include?('://')
check 'www not auto-linked', !ctl.send(:plain, 'www.evil.example').include?('www.')
check 'variables neutralised', !ctl.send(:plain, '{submitter.link}').match?(/[{}]/)
check 'html neutralised', !ctl.send(:plain, '<a href=x>y</a>').match?(/[<>]/)
check 'emphasis neutralised', !ctl.send(:plain, '**bold** ~~x~~').match?(/[*~]/)
check 'newline removed', !ctl.send(:plain, "a\nb").include?("\n")
check 'plus address kept', ctl.send(:plain, 'jane+hr@example.org') == 'jane+hr@example.org'
check 'umlaut name kept', ctl.send(:plain, 'Jörg Müller') == 'Jörg Müller'
check 'parentheses kept', ctl.send(:plain, '000014 Max (Max Peter Mustermann)') == '000014 Max (Max Peter Mustermann)'

ordered = [{ 'role' => 'Employer (ICODOS GmbH)', 'name' => 'A', 'email' => 'a@icodos.com' },
           { 'role' => 'Arbeitnehmer / Employee', 'name' => 'Jane Doe', 'email' => 'jane@example.org' }]
note = ctl.send(:first_signer_note, ordered, 'General/Signed Contracts/000099 Jane Doe', nil)
check 'note names the next signer', note.include?('Arbeitnehmer / Employee: Jane Doe, jane@example.org')
check 'note names the filing folder', note.include?('General/Signed Contracts/000099 Jane Doe')
check 'note does not name the first signer', !note.include?('a@icodos.com')
check 'note names no copy recipients when there are none', !note.include?('A copy of the signed PDF')

copied = C.allocate
copied.instance_variable_set(:@signed_copy_bcc, [{ 'email' => 'finance@icodos.com', 'source' => 'account setting' },
                                                 { 'email' => 'hr@icodos.com', 'source' => 'server default' }])
note = copied.send(:first_signer_note, ordered, 'General/Signed Contracts/000099 Jane Doe', nil)
check 'note names every copy recipient',
      note.include?('A copy of the signed PDF also goes to: finance@icodos.com, hr@icodos.com')

puts 'copy of the signed PDF (signed_copy_bcc)'

bcc = C::SignedCopyBcc
company = %w[icodos.com icodos.de]
check 'plain address', bcc.address(' hr@icodos.com ') == 'hr@icodos.com'
check 'display name form', bcc.address('Jane Doe <Jane.Doe@ICODOS.com>') == 'jane.doe@icodos.com'
check 'not an address', bcc.address('Jane Doe').nil? && bcc.address('a@b').nil? && bcc.address('<x> <y@z.de>').nil?
check 'company addresses accepted', bcc.parse(['a@icodos.com', 'B@icodos.de'], company) == [%w[a@icodos.com b@icodos.de], []]
check 'outside address refused in a call', bcc.parse(['a@icodos.com', 'x@evil.example'], company)[1].length == 1
check 'look-alike domain refused', bcc.parse(['x@icodos.com.evil.example', 'x@evil-icodos.com'], company)[1].length == 2
check 'duplicates kept once', bcc.parse(['a@icodos.com', 'A@icodos.com'], company) == [['a@icodos.com'], []]
check 'non-string refused', bcc.parse([{ 'email' => 'a@icodos.com' }, 7], company)[1].length == 2
check 'six addresses refused', !bcc.parse((1..6).map { |i| "p#{i}@icodos.com" }, company)[1].empty?
check 'server setting may name an outside mailbox', bcc.parse(['payroll@provider.example'], nil) == [['payroll@provider.example'], []]
check 'server setting split on commas', bcc.from_env(' a@icodos.com, ,b@icodos.com,') == %w[a@icodos.com b@icodos.com]
check 'empty server setting', bcc.from_env(nil) == [] && bcc.from_env('  ') == []
contracts = 'General/09 Legal Documents/10 Contracts/01 Employee contracts'
folders = bcc.folders_from_env(" /#{contracts}/ | General/Other ||")
check 'folders split on |, slashes trimmed', folders == [contracts, 'General/Other']
check 'employee folder below the setting', bcc.under?("#{contracts}/Signed Contracts/000063 Jane Doe", folders)
check 'the folder itself', bcc.under?(contracts, [contracts])
check 'time declarations are not below it',
      !bcc.under?('General/03 Public Financing/05 Reporting for public funded projects/03 Signed Off Time ' \
                  'Reporting Sheets/November 2026', [contracts])
check 'look-alike folder name is not below it', !bcc.under?("#{contracts} old/000063 Jane Doe", [contracts])
check 'a shorter path is not below it', !bcc.under?('General/09 Legal Documents', [contracts])
check 'decomposed accents match composed', bcc.under?("Gene\u0301ral/x", ["Gen\u00e9ral"])
check 'no folders: nothing is below', !bcc.under?(contracts, [])

puts 'email code per signer (4.2, D14)'

pair = [{ 'email' => 'a@icodos.com' }, { 'email' => 'jane@private.example' }]
codes = lambda do |policy, arg|
  ENV['ICODOS_CONTRACTS_EMAIL_CODE'] = policy
  c = C.allocate
  c.define_singleton_method(:mcp_params) { arg.nil? ? {} : { 'require_email_code' => arg } }
  c.send(:resolve_email_codes!, pair)
end
check 'default: outside address only', codes.call(nil, nil) == [false, true]
check 'external: outside address only', codes.call('external', nil) == [false, true]
check 'all: everyone', codes.call('all', nil) == [true, true]
check 'off: nobody', codes.call('off', nil) == [false, false]
check 'unknown value falls back to external', codes.call('on', nil) == [false, true]
check 'call says true: everyone', codes.call('off', true) == [true, true]
check 'call says false: nobody', codes.call('all', false) == [false, false]
check 'string "true" refused', (codes.call(nil, 'true') rescue C::InvalidArguments) == C::InvalidArguments
ENV.delete('ICODOS_CONTRACTS_EMAIL_CODE')

puts
if FAILS.empty?
  puts 'all checks passed'
else
  puts "#{FAILS.length} FAILED: #{FAILS.join(', ')}"
  exit 1
end

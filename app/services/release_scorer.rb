# frozen_string_literal: true

require "strscan"

class ReleaseScorer
  SCORE_VERSION = 3
  COMIC_ISSUE_EXACT_BONUS = 15
  COMIC_ISSUE_UNKNOWN_MAX_SCORE = 49
  FILE_SIZE_OUT_OF_RANGE_PENALTY = -40
  COMIC_ISSUE_VALUE_PATTERN = '\d+(?:\.\d+)?(?:[a-z]|-[a-z])?'

  WEIGHTS = {
    title: 40,      # How well does the release title match the book title?
    author: 20,     # Is the author name present in the release title?
    language: 25,   # Does it match the requested language?
    format: 10,     # Does the format (audiobook/ebook) match?
    health: 5
  }.freeze

  LEGACY_RELEASE_NOISE_WORDS = %w[
    epub pdf mobi azw azw3 fb2 ebook audiobook audio cbr cbz m4a m4b mp3 flac
    retail proper repack vbr unabridged abridged
    novel novels graphic comic comics manga
    file files cd cds disc discs
    hour hours hr hrs min mins minute minutes kbps
    chapters chaptered single collected
    edition editions printing reprint revised updated complete
    published publication copyright
    read narrated narrator
    volume
  ].freeze
  LEGACY_RELEASE_NOISE_WORDS_SET = LEGACY_RELEASE_NOISE_WORDS.to_set.freeze
  RELEASE_NOISE_WORDS = (LEGACY_RELEASE_NOISE_WORDS + %w[unabr illus illustrated wav alac]).freeze
  RELEASE_NOISE_WORDS_SET = RELEASE_NOISE_WORDS.to_set.freeze
  EXPLICIT_NARRATOR_NOISE_WORDS = (RELEASE_NOISE_WORDS_SET - %w[read min]).freeze
  RELEASE_STOPWORDS = %w[a an the of and or to for by with from in on at as].freeze
  TRAILING_SCENE_TRAILER = /
    (?:
      [\s"']*
    |
      (?:
        [\s"',;|]*[\(\[][^\(\[\)\]]+[\)\]]
      |
        ["']*\s+\p{Nd}\p{Nd}\p{Nd}?\p{Nd}?\s*kbps
      )
      (?:
        [\s"',;._\-\u2010-\u2015\u2212\/\u2215\u2044\u2571\u29F8|]*[\(\[][^\(\[\)\]]+[\)\]]
      |
        [\s"',;._\/\u2215\u2044\u2571\u29F8|]*\s\p{Nd}\p{Nd}\p{Nd}?\p{Nd}?\s*kbps
      )*
      [\s"',;._\-\u2010-\u2015\u2212\/\u2215\u2044\u2571\u29F8|]*
    )\z
  /ix
  UNWRAPPED_SCENE_TRAILER = /\A(?:[\s"']*|["']*\s+\p{Nd}\p{Nd}\p{Nd}?\p{Nd}?\s+kbps(?:\s+\p{Nd}\p{Nd}\p{Nd}?\p{Nd}?\s+kbps)*[\s"']*)\z/i
  WRAPPED_PREFIX_SCENE_TRAILER = /\A(?:[\s"']*|["']*\s+\p{Nd}\p{Nd}\p{Nd}?\p{Nd}?\s*kbps(?:\s+\p{Nd}\p{Nd}\p{Nd}?\p{Nd}?\s*kbps)*[\s"']*)\z/i
  SCENE_GROUP_RUN_PATTERN = /(?<![[:alnum:]])(?<run>[A-Za-z0-9]+(?:[-.\u2010-\u2015\u2212_\/\u2215\u2044\u2571\u29F8]+[A-Za-z0-9]+)+)(?![[:alnum:]])/
  SCENE_GROUP_RUN_SEGMENT = /[A-Za-z0-9]+/
  SCENE_GROUP_FORMAT_TOKENS = %w[epub ebook pdf mobi azw3 azw fb2 m4b m4a mp3 flac wav alac retail cbr cbz].to_set.freeze
  SCENE_GROUP_CHAIN_QUALIFIERS = (
    SCENE_GROUP_FORMAT_TOKENS.to_a +
    (RELEASE_NOISE_WORDS - %w[abridged chapters comic comics manga graphic collected complete volume]) +
    ReleaseParserService.language_tokens + %w[
      audiobooks lossless cbr mono stereo aax audible multi dual
      disk disks web rip hq hd digital khz hz bit bits k
      ogg opus aac wav wma alac ac3 dts ch
      deluxe special collector collectors anniversary centenary commemorative
      definitive pocket kindle expanded enhanced restored ed uk us
    ]
  ).to_set.freeze
  SCENE_GROUP_TECH_TOKEN = /\A(?:\d{2,6}(?:kbps|khz|hz|bit|k)?|\d{2,3}k\d{1,2}(?:hz)?|(?:ver|rev|v|r)\d+)\z/
  SCENE_GROUP_NAME_PATTERN = /\A[A-Za-z][A-Za-z0-9]{1,30}\z/
  TRAILING_SCENE_GROUP = /
    (?<=[\.\-\s_])
    (?<group>
      (?:epub|ebook|pdf|mobi|azw3|azw|fb2|m4b|m4a|mp3|flac|wav|alac|retail|cbr|cbz)
      (?:[\.\-\s_]+(?:epub|ebook|pdf|mobi|azw3|azw|fb2|m4b|m4a|mp3|flac|wav|alac|retail|cbr|cbz))*
      -
      (?<group_name>[A-Za-z][A-Za-z0-9]{1,30})
    )
    (?<trailer>#{TRAILING_SCENE_TRAILER})
  /ix
  LEGACY_TRAILING_SCENE_GROUP = /
    (?<=[\.\-\s_])
    (?:epub|ebook|pdf|mobi|azw3|azw|fb2|m4b|m4a|mp3|flac|retail|cbr|cbz)
    (?:[\.\-\s_]+(?:epub|ebook|pdf|mobi|azw3|azw|fb2|m4b|m4a|mp3|flac|retail|cbr|cbz))*
    -
    [A-Za-z][A-Za-z0-9]{1,30}
    \s*\z
  /ix
  SINGLE_TRAILING_BOOK_EXTENSION = /\.(?:epub|pdf|mobi|azw3?|fb2|m4b|m4a|mp3|flac|wav|cbr|cbz|zip)\z/i
  BRACKETED_ARCHIVE_TAG = /[\(\[]\s*(?:audiobook\s+)?zip\s*[\)\]]/i
  TRAILING_ZIP_EXTENSION = /\.zip(?![[:alnum:]])/i
  NARRATOR_NAME_WORD = /(?:[[:alpha:]]-[[:alpha:]]|[[:alpha:]][[:alpha:].'’‘]*(?:-[[:alpha:].'’‘][[:alpha:].'’‘]+)*)/i
  LEGACY_BRACKETED_NARRATOR_CREDIT = /
    [\(\[]\s*
    (?:(?:read|narrated)\s+by|narrator\s*[:\-])\s+
    (?<names>#{NARRATOR_NAME_WORD}(?:\s+#{NARRATOR_NAME_WORD}){0,5})
    \s*[\)\]]
  /ix
  BRACKETED_NARRATOR_CREDIT = /
    [\(\[]\s*
    (?:(?:read|narrated)\s+by|narrator\s*[:\-])\s+
    (?<names>#{NARRATOR_NAME_WORD}(?:\s+#{NARRATOR_NAME_WORD}){0,7})
    \s*[\)\]]
  /ix
  NON_NARRATOR_CREDIT_WORDS = %w[
    retelling variation adaptation parody summary workbook
    companion guide sequel annotated reimagining spinoff fanfic remix
  ].to_set.freeze
  SERIES_LEADING_CONTINUATION_WORDS = %w[and or with for by from of to in on at as].to_set.freeze
  CONTINUATION_ARROW_CHARS = "→⇒\u21A6\u2794\u279C\u279D\u279E\u279F\u27A0\u27A1\u27A2\u27A4\u27A5\u27F6\u27F9"
  CONTINUATION_SYMBOL_CHARS_NO_SLASH = "&+|~×\u2715\u2716\u2795\u2A2F#{CONTINUATION_ARROW_CHARS}"
  CONTINUATION_SYMBOLS = "#{CONTINUATION_SYMBOL_CHARS_NO_SLASH}/\u2215\u2044\u2571\u29F8"
  CONTINUATION_SYMBOLS_PATTERN = /(?:->|=>|[#{Regexp.escape(CONTINUATION_SYMBOLS)}])/
  CONTINUATION_SYMBOL_TOKENS = (CONTINUATION_SYMBOLS.chars + %w[-> => ;]).to_set.freeze
  SERIES_GAP_TOKEN_PATTERN = /[[:alnum:]]+|;|#{CONTINUATION_SYMBOLS_PATTERN}/
  COLLECTION_HEAD_WORDS = %w[collected complete].to_set.freeze
  COLLECTION_TAIL_WORDS = %w[novels works stories tales books editions volumes series trilogy collection set].to_set.freeze
  COLLECTION_DISQUALIFYING_PHRASES = [
    %w[collected novels],
    %w[collected works],
    %w[collected stories],
    %w[collected tales],
    %w[collected books],
    %w[collected editions],
    %w[collected volumes],
    %w[complete novels],
    %w[complete works],
    %w[complete stories],
    %w[complete tales],
    %w[complete series],
    %w[complete trilogy],
    %w[complete collection],
    %w[complete set],
    %w[complete books]
  ].to_set.freeze
  DISQUALIFYING_PHRASES = (COLLECTION_DISQUALIFYING_PHRASES.to_a + [
    %w[sound track],
    %w[sound tracks],
    %w[motion picture],
    %w[motion pictures],
    %w[original score],
    %w[film score],
    %w[movie score],
    %w[musical score],
    %w[stage play],
    %w[stage drama],
    %w[stage production],
    %w[stage performance],
    %w[stage recording],
    %w[stage reading],
    %w[stage readings],
    %w[staged reading],
    %w[staged readings],
    %w[dramatic reading],
    %w[dramatic readings],
    %w[live reading],
    %w[live readings],
    %w[radio reading],
    %w[radio readings],
    %w[abridged reading],
    %w[abridged readings],
    %w[shortened reading],
    %w[shortened readings],
    %w[simplified reading],
    %w[simplified readings],
    %w[condensed reading],
    %w[condensed readings],
    %w[shortened text],
    %w[shortened version],
    %w[shortened edition],
    %w[simplified text],
    %w[simplified version],
    %w[simplified edition],
    %w[condensed text],
    %w[abridged text],
    %w[adapted text],
    %w[radio play],
    %w[radio broadcast],
    %w[audio production],
    %w[radio production],
    %w[audio recording],
    %w[audio play],
    %w[audio drama],
    %w[audio theatre],
    %w[audio theater],
    %w[radio theatre],
    %w[radio theater],
    %w[graphic audio],
    %w[graphic audiobook],
    %w[graphic audiobooks],
    %w[radio drama],
    %w[bbc drama],
    %w[bbc dramas],
    %w[bbc radio],
    %w[bbc play],
    %w[bbc plays],
    %w[bbc adaptation],
    %w[bbc audio],
    %w[bbc broadcast],
    %w[full cast],
    %w[movie script],
    %w[box set],
    %w[study guide],
    %w[book summary],
    %w[cliff notes],
    %w[fan fiction],
    %w[short stories],
    %w[bonus stories],
    %w[sheet music],
    %w[piano score],
    %w[vocal score],
    %w[choral score],
    %w[guitar tab],
    %w[guitar tabs],
    %w[plot synopsis],
    %w[plot synopses],
    %w[critical essay],
    %w[critical essays],
    %w[new ending],
    %w[alternate ending],
    %w[alternative ending],
    %w[new finale],
    %w[alternate finale],
    %w[alternative finale],
    %w[new epilogue],
    %w[alternate epilogue],
    %w[alternative epilogue],
    %w[deleted scene],
    %w[deleted scenes],
    %w[character guide],
    %w[reading guide],
    %w[chapter summary],
    %w[chapter summaries],
    %w[book review],
    %w[book reviews],
    %w[study notes],
    %w[dramatized edition],
    %w[dramatised edition],
    %w[dramatized version],
    %w[dramatised version],
    %w[adapted edition],
    %w[adapted version],
    %w[reimagined edition],
    %w[reimagined version],
    %w[annotated edition],
    %w[condensed edition],
    %w[condensed version],
    %w[retold edition],
    %w[retold version],
    %w[extract only],
    %w[extracts only],
    %w[excerpt only],
    %w[excerpts only],
    %w[sample only],
    %w[preview only],
    %w[teaser only],
    %w[chapter only],
    %w[chapters only],
    %w[section only],
    %w[sections only],
    %w[episode only],
    %w[episodes only],
    %w[selected chapters],
    %w[selected chapter],
    %w[selected stories],
    %w[selected scenes],
    %w[selected passages],
    %w[selected excerpts],
    %w[selected extracts],
    %w[first chapter],
    %w[chapter one],
    %w[opening chapters],
    %w[sneak peek],
    %w[free sample],
    %w[free preview],
    %w[sample chapter],
    %w[sample chapters],
    %w[radio edit],
    %w[radio edits],
    %w[bonus chapter],
    %w[bonus chapters],
    %w[preview chapter],
    %w[preview chapters],
    %w[excerpt chapter],
    %w[audio clip],
    %w[audio clips],
    %w[directors cut],
    %w[director cut],
    %w[authors cut],
    %w[author cut],
    %w[final cut],
    %w[discussion question],
    %w[discussion questions],
    %w[reading question],
    %w[reading questions],
    %w[comprehension question],
    %w[comprehension questions],
    %w[review question],
    %w[review questions],
    %w[practice question],
    %w[practice questions],
    %w[chapter question],
    %w[chapter questions],
    %w[exam question],
    %w[exam questions],
    %w[test question],
    %w[test questions],
    %w[essay question],
    %w[essay questions],
    %w[homework question],
    %w[homework questions],
    %w[easy reader],
    %w[easy readers],
    %w[graded reader],
    %w[graded readers],
    %w[leveled reader],
    %w[leveled readers],
    %w[levelled reader],
    %w[levelled readers],
    %w[reading companion],
    %w[study companion],
    %w[key takeaway],
    %w[key takeaways],
    %w[key point],
    %w[key points],
    %w[key insight],
    %w[key insights],
    %w[key concept],
    %w[key concepts],
    %w[key theme],
    %w[key themes],
    %w[key idea],
    %w[key ideas],
    %w[main point],
    %w[main points],
    %w[main idea],
    %w[main ideas],
    %w[big idea],
    %w[big ideas],
    %w[core idea],
    %w[core ideas],
    %w[executive summary],
    %w[quick summary],
    %w[brief summary],
    %w[short summary],
    %w[complete summary],
    %w[full summary],
    %w[detailed summary],
    %w[actionable insights],
    %w[deep dive],
    %w[close reading],
    %w[thematic analysis],
    %w[thematic exploration],
    %w[thematic study],
    %w[thematic guide],
    %w[thematic overview],
    %w[literary exploration],
    %w[critical exploration],
    %w[character exploration],
    %w[world building],
    %w[lore guide],
    %w[lore exploration],
    %w[story breakdown],
    %w[narrative analysis],
    %w[symbolism analysis],
    %w[historical context],
    %w[cultural context],
    %w[author interview],
    %w[author bio],
    %w[author biography],
    %w[author profile],
    %w[book briefing],
    %w[chapter briefing],
    %w[debate brief],
    %w[debate guide],
    %w[policy brief],
    %w[research brief],
    %w[executive brief],
    %w[book brief],
    %w[summary brief],
    %w[resume detaille],
    %w[comentario literario],
    %w[fiche de lecture],
    %w[guia de lectura],
    %w[guia de estudio],
    %w[scholarly article],
    %w[scholarly articles],
    %w[journal article],
    %w[journal articles],
    %w[research article],
    %w[research articles],
    %w[review article],
    %w[review articles],
    %w[academic article],
    %w[academic articles],
    %w[academic paper],
    %w[academic papers],
    %w[research paper],
    %w[research papers],
    %w[term paper],
    %w[term papers],
    %w[white paper],
    %w[white papers],
    %w[working paper],
    %w[working papers],
    %w[position paper],
    %w[conference paper],
    %w[midterm exam],
    %w[midterm exams],
    %w[final exam],
    %w[final exams],
    %w[oral exam],
    %w[oral exams],
    %w[written exam],
    %w[written exams],
    %w[mock exam],
    %w[mock exams],
    %w[sample exam],
    %w[sample exams],
    %w[exam review],
    %w[exam prep],
    %w[test prep],
    %w[study exam],
    %w[case study],
    %w[case studies],
    %w[literature review],
    %w[peer review],
    %w[class notes],
    %w[course notes],
    %w[student notes],
    %w[teacher notes],
    %w[faculty guide],
    %w[instructor notes],
    %w[reading packet],
    %w[course packet],
    %w[character profile],
    %w[character profiles],
    %w[character dossier],
    %w[character dossiers],
    %w[character guide],
    %w[character guides],
    %w[character list],
    %w[character lists],
    %w[character study],
    %w[character studies],
    %w[character analysis],
    %w[character bio],
    %w[character bios],
    %w[character biography],
    %w[character biographies],
    %w[character index],
    %w[character summary],
    %w[character summaries],
    %w[reader response],
    %w[reader responses],
    %w[reader guide],
    %w[reader guides],
    %w[readers guide],
    %w[readers guides],
    %w[reader companion],
    %w[readers companion],
    %w[reader notes],
    %w[readers notes],
    %w[reader digest],
    %w[listener guide],
    %w[listeners guide],
    %w[plot summary],
    %w[plot summaries],
    %w[plot overview],
    %w[plot analysis],
    %w[plot breakdown],
    %w[chapter summary],
    %w[chapter summaries],
    %w[chapter notes],
    %w[chapter analysis],
    %w[chapter breakdown],
    %w[chapter review],
    %w[chapter reviews],
    %w[theme analysis],
    %w[literary analysis],
    %w[literary criticism],
    %w[literary guide],
    %w[critical analysis],
    %w[critical essays],
    %w[critical guide],
    %w[critical study],
    %w[critical companion],
    %w[critical edition],
    %w[book review],
    %w[book reviews],
    %w[book summary],
    %w[book summaries],
    %w[book analysis],
    %w[book notes],
    %w[book guide],
    %w[book discussion],
    %w[book talk],
    %w[book report],
    %w[book reports],
    %w[reading guide],
    %w[reading guides],
    %w[book club],
    %w[book clubs],
    %w[book group],
    %w[book groups],
    %w[reading group],
    %w[reading groups],
    %w[reading circle],
    %w[reading circles],
    %w[study group],
    %w[study groups],
    %w[discussion group],
    %w[discussion groups],
    %w[learning card],
    %w[learning cards],
    %w[study card],
    %w[study cards],
    %w[flash card],
    %w[flash cards],
    %w[vocabulary card],
    %w[vocabulary cards],
    %w[trivia card],
    %w[trivia cards],
    %w[quiz card],
    %w[quiz cards],
    %w[prompt card],
    %w[prompt cards],
    %w[task card],
    %w[task cards],
    %w[activity card],
    %w[activity cards],
    %w[game card],
    %w[game cards],
    %w[character card],
    %w[character cards],
    %w[recipe card],
    %w[recipe cards],
    %w[collector card],
    %w[collector cards],
    %w[index card],
    %w[index cards],
    %w[note card],
    %w[note cards],
    %w[fact card],
    %w[fact cards],
    %w[quote card],
    %w[quote cards],
    %w[action figure],
    %w[action figures],
    %w[vinyl figure],
    %w[vinyl figures],
    %w[collectible figure],
    %w[collectible figures],
    %w[collector figure],
    %w[collector figures],
    %w[miniature figure],
    %w[miniature figures],
    %w[pop figure],
    %w[pop figures],
    %w[toy figure],
    %w[toy figures],
    %w[model kit],
    %w[model kits],
    %w[building set],
    %w[building sets],
    %w[play set],
    %w[play sets],
    %w[toy set],
    %w[toy sets],
    %w[gift box],
    %w[gift boxes],
    %w[collector box],
    %w[collectors box],
    %w[display stand],
    %w[enamel pin],
    %w[enamel pins],
    %w[lapel pin],
    %w[lapel pins],
    %w[tote bag],
    %w[tote bags],
    %w[coffee mug],
    %w[coffee mugs],
    %w[throw blanket],
    %w[wall art],
    %w[art poster],
    %w[art posters],
    %w[canvas print],
    %w[canvas prints],
    %w[framed print],
    %w[framed prints],
    %w[coloring kit],
    %w[craft kit],
    %w[sewing pattern],
    %w[knitting pattern],
    %w[crochet pattern],
    %w[embroidery pattern],
    %w[quilt pattern],
    %w[teaching guide],
    %w[teaching guides],
    %w[teacher guide],
    %w[teachers guide],
    %w[lesson plan],
    %w[lesson plans],
    %w[answer key],
    %w[answer keys],
    %w[solution manual],
    %w[solution manuals],
    %w[solutions manual],
    %w[solutions manuals],
    %w[study questions],
    %w[quiz questions],
    %w[practice test],
    %w[practice tests],
    %w[practice exam],
    %w[practice exams],
    %w[test bank],
    %w[test banks],
    %w[teacher edition],
    %w[teachers edition],
    %w[instructor manual],
    %w[instructors manual],
    %w[instructor guide],
    %w[instructors guide],
    %w[activity book],
    %w[activity pack],
    %w[coloring book],
    %w[colouring book],
    %w[sticker book],
    %w[companion guide],
    %w[reading notes],
    %w[study sheet],
    %w[cheat sheet],
    %w[supplemental material],
    %w[supplemental materials],
    %w[supplementary material],
    %w[supplementary materials],
    %w[reading exercise],
    %w[reading exercises],
    %w[study exercise],
    %w[study exercises],
    %w[practice exercise],
    %w[practice exercises],
    %w[comprehension exercise],
    %w[comprehension exercises],
    %w[bonus material],
    %w[bonus materials],
    %w[extra material],
    %w[extra materials],
    %w[reference material],
    %w[reference materials],
    %w[teaching material],
    %w[teaching materials],
    %w[teacher material],
    %w[teachers material],
    %w[course material],
    %w[course materials],
    %w[study material],
    %w[study materials],
    %w[training manual],
    %w[training manuals],
    %w[user manual],
    %w[user manuals],
    %w[reference guide],
    %w[reference guides],
    %w[field guide],
    %w[field guides],
    %w[pocket guide],
    %w[pocket guides],
    %w[quick guide],
    %w[quick guides],
    %w[classroom activity],
    %w[classroom activities],
    %w[teacher resource],
    %w[teacher resources],
    %w[teachers resource],
    %w[teachers resources],
    %w[educator guide],
    %w[educator guides],
    %w[student guide],
    %w[student guides],
    %w[student edition],
    %w[student workbook],
    %w[discussion prompt],
    %w[discussion prompts],
    %w[writing prompt],
    %w[writing prompts],
    %w[reading comprehension],
    %w[study pack],
    %w[activity sheet],
    %w[activity sheets],
    %w[vocabulary builder],
    %w[vocabulary builders],
    %w[teacher training],
    %w[instructor training],
    %w[staff training],
    %w[language learning],
    %w[self study],
    %w[study skills],
    %w[reading skills],
    %w[writing skills],
    %w[test preparation],
    %w[exam preparation],
    %w[skill builder],
    %w[skill builders],
    %w[word list],
    %w[word lists],
    %w[vocabulary list],
    %w[vocabulary lists],
    %w[reading list],
    %w[reading lists],
    %w[teacher pack],
    %w[teachers pack],
    %w[classroom pack],
    %w[lesson pack],
    %w[teaching pack],
    %w[student pack],
    %w[missing page],
    %w[missing pages],
    %w[missing chapter],
    %w[missing chapters],
    %w[missing track],
    %w[missing tracks],
    %w[missing file],
    %w[missing files],
    %w[missing part],
    %w[missing parts],
    %w[missing audio],
    %w[missing end],
    %w[missing ending],
    %w[advance reader],
    %w[uncorrected proof],
    %w[rough draft],
    %w[early draft],
    %w[first draft],
    %w[visual novel],
    %w[visual novels],
    %w[picture book],
    %w[picture books],
    %w[board book],
    %w[board books],
    %w[game guide],
    %w[strategy guide],
    %w[video game],
    %w[board game],
    %w[board games],
    %w[video games],
    %w[computer game],
    %w[computer games],
    %w[console game],
    %w[console games],
    %w[mobile game],
    %w[mobile games],
    %w[pc game],
    %w[pc games],
    %w[arcade game],
    %w[arcade games],
    %w[browser game],
    %w[browser games],
    %w[online game],
    %w[online games],
    %w[handheld game],
    %w[handheld games],
    %w[interactive game],
    %w[interactive games],
    %w[action game],
    %w[action games],
    %w[simulation game],
    %w[simulation games],
    %w[indie game],
    %w[indie games],
    %w[retro game],
    %w[retro games],
    %w[text game],
    %w[text games],
    %w[audio game],
    %w[audio games],
    %w[kids game],
    %w[kids games],
    %w[educational game],
    %w[educational games],
    %w[learning game],
    %w[learning games],
    %w[travel game],
    %w[travel games],
    %w[solo game],
    %w[solo games],
    %w[tactical game],
    %w[tactical games],
    %w[horror game],
    %w[horror games],
    %w[racing game],
    %w[racing games],
    %w[fighting game],
    %w[fighting games],
    %w[sports game],
    %w[sports games],
    %w[survival game],
    %w[survival games],
    %w[rhythm game],
    %w[rhythm games],
    %w[sandbox game],
    %w[sandbox games],
    %w[memory match],
    %w[memory matches],
    %w[memory card],
    %w[memory cards],
    %w[word match],
    %w[word matches],
    %w[picture match],
    %w[picture matches],
    %w[tile match],
    %w[tile matches],
    %w[card match],
    %w[card matches],
    %w[match game],
    %w[match games],
    %w[matching card],
    %w[matching cards],
    %w[scavenger hunt],
    %w[scavenger hunts],
    %w[treasure hunt],
    %w[treasure hunts],
    %w[word hunt],
    %w[word hunts],
    %w[interactive fiction],
    %w[interactive story],
    %w[interactive stories],
    %w[interactive book],
    %w[interactive books],
    %w[game walkthrough],
    %w[strategy walkthrough],
    %w[cheat code],
    %w[cheat codes],
    %w[point and click],
    %w[hack and slash],
    %w[roll and write],
    %w[pick and play],
    %w[drag and drop],
    %w[click and play],
    %w[tower defense],
    %w[turn based],
    %w[real time],
    %w[open world],
    %w[side scrolling],
    %w[first person],
    %w[third person],
    %w[dungeon crawler],
    %w[dungeon crawlers],
    %w[dungeon crawl],
    %w[dungeon crawls],
    %w[hex crawl],
    %w[hex crawls],
    %w[point crawl],
    %w[point crawls],
    %w[making of],
    %w[behind the scenes],
    %w[behind scenes],
    %w[special features],
    %w[bonus features],
    %w[deleted scenes],
    %w[extended scenes],
    %w[concept art],
    %w[production art],
    %w[character art],
    %w[cover art],
    %w[fan art],
    %w[official art],
    %w[tie in],
    %w[tie ins],
    %w[movie tie in],
    %w[film tie in],
    %w[tv tie in],
    %w[photo album],
    %w[sticker album],
    %w[miniature set],
    %w[miniatures set],
    %w[game aid],
    %w[game aids],
    %w[play aid],
    %w[play aids],
    %w[player aid],
    %w[player aids],
    %w[reference sheet],
    %w[reference sheets],
    %w[reference card],
    %w[reference cards],
    %w[quick reference],
    %w[battle map],
    %w[battle maps],
    %w[tactical map],
    %w[tactical maps],
    %w[world map],
    %w[world maps],
    %w[poster map],
    %w[poster maps],
    %w[folding map],
    %w[foldout map],
    %w[film script],
    %w[movie script],
    %w[shooting script],
    %w[sketch gallery],
    %w[art gallery],
    %w[photo gallery],
    %w[image gallery],
    %w[concept sketches],
    %w[production notes],
    %w[director notes],
    %w[liner notes],
    %w[program notes],
    %w[sleeve notes],
    %w[study notes],
    %w[lecture notes],
    %w[city builder],
    %w[deck building],
    %w[worker placement],
    %w[area control],
    %w[trick taking],
    %w[social deduction],
    %w[hidden role],
    %w[match three],
    %w[beat em up],
    %w[shoot em up],
    %w[dating sim],
    %w[life sim],
    %w[flight sim],
    %w[idle clicker],
    %w[party game],
    %w[party games],
    %w[drinking game],
    %w[drinking games],
    %w[guessing game],
    %w[guessing games],
    %w[memory game],
    %w[memory games],
    %w[matching game],
    %w[matching games],
    %w[puzzle game],
    %w[puzzle games],
    %w[word game],
    %w[word games],
    %w[word search],
    %w[word searches],
    %w[word find],
    %w[word finds],
    %w[word scramble],
    %w[word scrambles],
    %w[word jumble],
    %w[word jumbles],
    %w[word puzzle],
    %w[word puzzles],
    %w[word ladder],
    %w[word ladders],
    %w[word association],
    %w[letter search],
    %w[number search],
    %w[number puzzle],
    %w[number puzzles],
    %w[logic puzzle],
    %w[logic puzzles],
    %w[picture puzzle],
    %w[picture puzzles],
    %w[jigsaw puzzle],
    %w[jigsaw puzzles],
    %w[crossword puzzle],
    %w[crossword puzzles],
    %w[sudoku puzzle],
    %w[sudoku puzzles],
    %w[maze puzzle],
    %w[maze puzzles],
    %w[maze book],
    %w[maze books],
    %w[riddle book],
    %w[riddle books],
    %w[riddle game],
    %w[riddle games],
    %w[brain teaser],
    %w[brain teasers],
    %w[brain game],
    %w[brain games],
    %w[hidden object],
    %w[hidden objects],
    %w[hidden picture],
    %w[hidden pictures],
    %w[spot difference],
    %w[find difference],
    %w[dot to dot],
    %w[connect the dots],
    %w[color by number],
    %w[colour by number],
    %w[paint by number],
    %w[coloring page],
    %w[coloring pages],
    %w[colouring page],
    %w[colouring pages],
    %w[coloring sheet],
    %w[coloring sheets],
    %w[colouring sheet],
    %w[colouring sheets],
    %w[activity page],
    %w[activity pages],
    %w[dice game],
    %w[dice games],
    %w[family game],
    %w[family games],
    %w[group game],
    %w[group games],
    %w[classroom game],
    %w[classroom games],
    %w[parlor game],
    %w[parlor games],
    %w[parlour game],
    %w[parlour games],
    %w[social game],
    %w[social games],
    %w[deduction game],
    %w[deduction games],
    %w[mystery game],
    %w[mystery games],
    %w[escape game],
    %w[escape games],
    %w[escape room],
    %w[escape rooms],
    %w[strategy game],
    %w[strategy games],
    %w[adventure game],
    %w[adventure games],
    %w[cooperative game],
    %w[cooperative games],
    %w[miniature game],
    %w[miniature games],
    %w[miniatures game],
    %w[miniatures games],
    %w[war game],
    %w[war games],
    %w[trading card],
    %w[trading cards],
    %w[collectible card],
    %w[collectible cards],
    %w[playing card],
    %w[playing cards],
    %w[card deck],
    %w[card decks],
    %w[tarot deck],
    %w[tarot decks],
    %w[tarot card],
    %w[tarot cards],
    %w[oracle deck],
    %w[oracle decks],
    %w[oracle card],
    %w[oracle cards],
    %w[game book],
    %w[game books],
    %w[game rules],
    %w[core rules],
    %w[basic rules],
    %w[advanced rules],
    %w[starter rules],
    %w[quick rules],
    %w[house rules],
    %w[optional rules],
    %w[expanded rules],
    %w[official rules],
    %w[quick start],
    %w[rule set],
    %w[rule sets],
    %w[player handbook],
    %w[players handbook],
    %w[player guide],
    %w[players guide],
    %w[gamemaster guide],
    %w[gamemasters guide],
    %w[loremaster guide],
    %w[loremasters guide],
    %w[loremaster screen],
    %w[gm screen],
    %w[dm screen],
    %w[referee screen],
    %w[keeper screen],
    %w[starter box],
    %w[boxed set],
    %w[campaign book],
    %w[campaign books],
    %w[adventure book],
    %w[adventure books],
    %w[scenario book],
    %w[scenario books],
    %w[monster manual],
    %w[monster manuals],
    %w[creature codex],
    %w[setting book],
    %w[setting guide],
    %w[world book],
    %w[character folio],
    %w[character pack],
    %w[dice set],
    %w[map pack],
    %w[map folio],
    %w[game manual],
    %w[game manuals],
    %w[game master],
    %w[game pack],
    %w[game kit],
    %w[game set],
    %w[game night],
    %w[rule book],
    %w[rule books],
    %w[source book],
    %w[source books],
    %w[character sheet],
    %w[character sheets],
    %w[score sheet],
    %w[score sheets],
    %w[score card],
    %w[score cards],
    %w[campaign setting],
    %w[campaign guide],
    %w[adventure module],
    %w[adventure modules],
    %w[adventure pack],
    %w[adventure packs],
    %w[adventure path],
    %w[adventure paths],
    %w[campaign module],
    %w[campaign modules],
    %w[campaign pack],
    %w[campaign packs],
    %w[campaign box],
    %w[campaign supplement],
    %w[campaign sourcebook],
    %w[campaign handbook],
    %w[campaign diary],
    %w[campaign journal],
    %w[campaign log],
    %w[scenario module],
    %w[scenario modules],
    %w[scenario pack],
    %w[scenario packs],
    %w[rpg supplement],
    %w[rpg supplements],
    %w[roleplaying supplement],
    %w[roleplaying module],
    %w[game module],
    %w[game modules],
    %w[game supplement],
    %w[game supplements],
    %w[starter module],
    %w[module pack],
    %w[monster codex],
    %w[rules codex],
    %w[lore codex],
    %w[starter set],
    %w[expansion pack],
    %w[expansion packs],
    %w[booster pack],
    %w[booster packs],
    %w[quiz game],
    %w[quiz games],
    %w[trivia book],
    %w[trivia books],
    %w[trivia night],
    %w[trivia pack],
    %w[trivia challenge],
    %w[joke book],
    %w[joke books],
    %w[fact book],
    %w[fact books],
    %w[quote book],
    %w[quote books],
    %w[recipe book],
    %w[recipe books],
    %w[cocktail book],
    %w[cocktail books],
    %w[baking book],
    %w[baking books],
    %w[craft book],
    %w[craft books],
    %w[pattern book],
    %w[pattern books],
    %w[sticker pack],
    %w[sticker packs],
    %w[sticker sheet],
    %w[sticker sheets],
    %w[art book],
    %w[art books],
    %w[art print],
    %w[art prints],
    %w[photo book],
    %w[photo books],
    %w[gift book],
    %w[gift set],
    %w[paper doll],
    %w[paper dolls],
    %w[paper craft],
    %w[paper crafts],
    %w[cross stitch],
    %w[paint book],
    %w[drawing book],
    %w[sketch book],
    %w[sketch books],
    %w[roleplaying game],
    %w[roleplaying games],
    %w[role playing game],
    %w[role playing games],
    %w[role playing],
    %w[roleplay game],
    %w[roleplay games],
    %w[role play],
    %w[role play game],
    %w[role play games],
    %w[tabletop game],
    %w[tabletop games],
    %w[card game],
    %w[card games],
    %w[trivia game],
    %w[trivia games],
    %w[quiz book],
    %w[quiz books],
    %w[puzzle book],
    %w[puzzle books],
    %w[rpg module],
    %w[audio commentary],
    %w[director commentary],
    %w[listening practice],
    %w[reading practice],
    %w[speaking practice],
    %w[writing practice],
    %w[grammar practice],
    %w[pronunciation practice],
    %w[vocabulary practice],
    %w[language practice],
    %w[listening comprehension],
    %w[listening exercise],
    %w[listening exercises],
    %w[listening skills],
    %w[speaking skills],
    %w[conversation practice],
    %w[audio drills],
    %w[language drills]
  ]).to_set.freeze
  COMPACT_TECHNICAL_QUALIFIERS = %w[
    audiobooks audiobook ebooks ebook epub mobi azw3 azw fb2 cbz cbr pdf
    flac alac aiff mp3 m4b m4a aac ogg opus wma wav aax
    unabridged unabr lossless lossy hires audible cdrip webdl chaptered digital
    vbr kbps khz stereo mono
    discs disc disks disk cds cd
    retail repack proper deluxe audio zip hq lq hd sd fix real
  ].freeze
  COMPOUND_DERIVATIVE_PREFIXES = (
    COMPACT_TECHNICAL_QUALIFIERS +
    %w[
      books book radio bbc
      illustrated illustrations revised expanded updated remastered anniversary anniversay collectors collector
      commemorative definitive extended restored uncut uncensored
      hardcover paperback signed limited special
    ]
  ).uniq.freeze
  COMPACT_TECHNICAL_SUFFIXES = COMPACT_TECHNICAL_QUALIFIERS
  COMPOUND_DERIVATIVE_SUFFIXES = %w[
    audiobooks audiobook collections collection productions production
    recordings recording readings reading unabridged editions edition versions version
    summaries summary synopses synopsis highlights highlight excerpts excerpt
    samples sample specials special abridged theatre theater chapters chapter
    episodes episode sections section lectures lecture previews preview
    teasers teaser samplers sampler extracts extract lessons lesson
    stories story scripts script bundles bundle guides guide dramas drama
    scores score essays essay novels novel comics comic endings ending
    tracks track retail repack proper deluxe ebook files file discs disc
    notes note plays play music audio books book packs pack epub mobi flac
    text boxset sets set edits edit cuts cut cast show shows tape tapes
    live clips clip scenes scene issues issue bonus extras extra only
    illustrated revised expanded updated remastered anniversary collectors collector
    commemorative definitive extended annotated restored uncut uncensored
    hardcover paperback digital signed limited
    stereo mono kbps khz azw3 opus real aac ogg wma wav vbr cbr azw fb2 cbz fix
    cds mp3 m4b m4a pdf zip box hq lq hd sd cd
  ].freeze
  UNAMBIGUOUS_COMPOUND_DERIVATIVE_SUFFIXES = %w[
    adaptation adaptations dramatization dramatizations dramatisation dramatisations
    novelization novelizations novelisation novelisations retelling retellings
    reimagining reimaginings parody parodies soundtrack soundtracks
    screenplay screenplays stageplay stageplays teleplay teleplays
    abridgment abridgments abridgement abridgements condensation condensations commentary commentaries
    anthology anthologies compendium compendiums omnibus
    synopsis synopses criticism critique critiques
    studyguide studyguides cliffnotes sparknotes fanfiction fanfic
    spinoff spinoffs workbook workbooks sheetmusic karaoke tablature
    artbook artbooks cookbook cookbooks radiodrama audiodrama audioplay
    drama dramas fullcast
    graphicaudio graphicnovel graphicnovels
    broadcast broadcasts performance performances recording recordings
    podcast podcasts interview interviews documentary documentaries
    theatrical theatre theater cinematic broadway musical musicals
    libretto transcript transcripts concert concerts symphony symphonies
    orchestra orchestral instrumental arrangement arrangements
    overview overviews outline outlines breakdown breakdowns trivia
    retrospective retrospectives encyclopedia encyclopedias lexicon lexicons
    glossary glossaries concordance concordances sampler samplers
    teaser teasers highlight highlights outtake outtakes preview previews
    excerpt excerpts
    adapted reimagined parodied summarized summarised dramatized dramatised
    novelized novelised retold annotated condensed shortened simplified unofficial unauthorized
    unauthorised remixed prequel prequels sequel sequels epilogue epilogues
    prologue prologues companion companions summary summaries
    adaptacion adaptacao radiofonica radiofonico radionovela radioteatro
    dramatizacion dramatizacao horspiel hoerspiel radiodramma hoorspel
    radiophonique reenactment reenactments rewritten rewrite rewrites
    pastiche pastiches spoof spoofs mashup mashups
    maps map finale finales printable printables wallpaper wallpapers
    bookmark bookmarks bookplate bookplates worksheet worksheets
    handout handouts flashcard flashcards diagram diagrams blueprint blueprints
    gazetteer gazetteers bestiary bestiaries guidebook guidebooks
    answerkey answerkeys solutionmanual solutionmanuals solutionsmanual
    testbank testbanks cheatsheet cheatsheets coloringbook colouringbook activitybook
    questions supplemental supplementary exercises curriculum syllabus homework coursework walkthrough walkthroughs
    classroom activities tutorial tutorials rubric rubrics manuals manual solutions answers
    toolkit toolkits assessment assessments testprep examprep reproducibles
    vocabulary builder builders training grammar phonics dictionary dictionaries thesaurus
    phrasebook phrasebooks coursebook coursebooks textbook textbooks masterclass masterclasses
    bootcamp bootcamps homeschool homeschooling selfstudy visualnovel visualnovels strategyguide gameguide
    roleplaying roleplay roleplays roleplayer roleplayers tabletop rulebook rulebooks sourcebook sourcebooks boardgame boardgames cardgame cardgames videogame videogames
    wordsearch wordsearches crossword crosswords sudoku sudokus anagram anagrams acrostic acrostics cryptogram cryptograms wordplay brainteaser brainteasers jigsaw jigsaws puzzle puzzles wordfind wordfinds wordscramble wordscrambles lettersearch numbersearch
    partygame partygames puzzlegame puzzlegames wordgame wordgames triviagame triviagames drinkinggame drinkinggames guessinggame guessinggames memorygame memorygames matchinggame matchinggames escapegame escapegames mysterygame mysterygames strategygame strategygames adventuregame adventuregames familygame familygames dicegame dicegames wargame wargames
    deckbuilder deckbuilding playmat playmats scorecard scorecards scoresheet scoresheets charactersheet charactersheets statblock statblocks playtest playtests gamemaster dungeonmaster campaignguide adventurepath
    mazebook mazebooks stickerbook stickerbooks papercraft papercrafts origami crochet knitting crossstitch embroidery needlepoint scrapbook scrapbooks sketchbook sketchbooks dottodot paintbynumber colorbynumber colourbynumber
    computer console consoles arcade handheld handhelds browser multiplayer singleplayer simulator simulators simulation simulations emulator emulators software firmware playthrough playthroughs speedrun speedruns gaming gamer gamers esports ttrpg mmorpg jrpg larp roguelike roguelikes platformer platformers
    computergame computergames consolegame consolegames mobilegame mobilegames pcgame pcgames arcadegame arcadegames browsergame browsergames onlinegame onlinegames handheldgame handheldgames actiongame actiongames indiegame indiegames retrogame retrogames textgame textgames audiogame audiogames kidsgame kidsgames travelgame travelgames sologame sologames tacticalgame tacticalgames horrorgame horrorgames racinggame racinggames fightinggame fightinggames sportsgame sportsgames survivalgame survivalgames rhythmgame rhythmgames sandboxgame sandboxgames
    memorymatch wordmatch picturematch tilematch cardmatch
    bingo mahjong solitaire scrabble charades pictionary hangman chess checkers domino dominoes checklist checklists logbook logbooks doodle doodles doodling cutout cutouts postcard postcards stationery keepsake keepsakes souvenir souvenirs collectible collectibles figurine figurines plushie plushies cosplay merchandise merch
    click clicker dlc dlcs ova ovas oad oads sfx bgm rom roms apk apks mod mods modpack modpacks addon addons plugin plugins patch patches hotfix hotfixes faq faqs diy ccg tcg lcg fps rts mmo pnp npc npcs sdk wip dvd dvds vhs bluray camrip webrip
    tile tiles matching match matches gameplay minigame minigames playset playsets ruleset rulesets splatbook splatbooks decklist decklists meeple meeples cardstock foldable foldables gacha shooter shooters brawler brawlers metroidvania soulsborne soulslike speedrunner cheatcode cheatcodes expansion expansions
    rules quickstart quickstarts loremaster gmscreen dmscreen corerules basicrules starterrules
    module modules scenario scenarios atlas atlases almanac almanacs handbook handbooks playbook playbooks fieldbook fieldbooks databook databooks factbook factbooks lorebook lorebooks worldbook worldbooks spellbook spellbooks monograph monographs dissertation dissertations chronology chronologies timeline timelines catalog catalogs catalogue catalogues directory directories calendar calendars planner planners notebook notebooks campaignmodule campaignmodules adventuremodule adventuremodules scenariomodule scenariomodules worldatlas mapbook mapbooks referencebook referencebooks companionbook companionbooks
    miniature miniatures dungeoncrawl dungeoncrawls dungeoncrawler dungeoncrawlers hexcrawl hexcrawls pointcrawl pointcrawls battlemap battlemaps playaid playaids gameaid gameaids tiein tieins makingof fanart conceptart coverart soundboard soundboards soundeffect soundeffects ringtone ringtones screensaver screensavers diorama dioramas papermodel papermodels standee standees costume costumes recipe recipes cocktail cocktails
    learning keychain keychains lanyard lanyards bookend bookends bobblehead bobbleheads statuette statuettes plush toys actionfigure actionfigures learningcard learningcards taskcard taskcards triviacard triviacards gamecard gamecards readinggroup readinggroups bookgroup bookgroups studygroup studygroups discussiongroup discussiongroups
    dossier dossiers characterprofile characterprofiles characterdossier characterdossiers readerresponse readerresponses
    takeaway takeaways keytakeaway keytakeaways thematic worldbuilding soundscape soundscapes mixtape mixtapes playlist playlists devotional devotionals affirmation affirmations webinar webinars seminar seminars symposium briefing briefings exegesis deconstruction asmr binaural
    midterm midterms scholarly whitepaper whitepapers pamphlet pamphlets brochure brochures booklet booklets leaflet leaflets newsletter newsletters periodical periodicals editorial editorials exam exams
    debate debates resume resumes comentario comentarios analisis analise analises resena resenas resenha resenhas litteraire litteraires studienfuhrer arbeitsbuch ubungsbuch uebungsbuch rezension rezensionen handbuch kompendium recensione recensioni studiegids werkboek commentaar
    besprechung besprechungen buchbesprechung buchbesprechungen literarisch literarische literarischer literarisches interpretationen studienbuch lehrbuch begleitbuch werkfuhrer werkfuehrer buchkritik lektuerehilfe einfuhrung einfuehrung
    kritik kritiken kompakt literatur literaturkritik kurzfassung kurzfassungen zusammenfassung zusammenfassungen inhaltsangabe inhaltsangaben kommentar kommentare analyse analysen interpretation erlauterung erlaeuterung uberblick ueberblick studienfuehrer lesefuhrer lesefuehrer lesehilfe lernhilfe lekturehilfe worterbuch woerterbuch lexikon
    fassung fassungen bearbeitung bearbeitungen adaption adaptionen inszenierung inszenierungen auszug auszuge auszuege leseprobe leseproben horprobe hoerprobe horproben hoerproben begleiter begleitheft kommentarheft arbeitsheft ubungsheft uebungsheft prufungsheft pruefungsheft interpretationshilfe interpretationshilfen prufungsbuch pruefungsbuch ratgeber leitfaden spickzettel abiturwissen schulwissen pflichtlekture pflichtlektuere gesamtausgabe gesamtausgaben sammelband sammelbande sammelbaende komplettausgabe komplettausgaben lektureschlussel lektuereschluessel losungsschlussel loesungsschluessel antwortschlussel antwortschluessel textschlussel textschluessel interpretationsschlussel interpretationsschluessel
    recensie recensies boekbespreking boekenbespreking bespreking besprekingen samenvatting samenvattingen literair literaire letterkundig letterkundige bewerking bewerkingen verkort verkorte ingekort ingekorte beknopt beknopte luisterspel uittreksel uittreksels leeswijzer leesgids studiewijzer boekverslag boekverslagen
    critica criticas recension recensions chronique chroniques letteratura critico compendio riassunto sintesi sintese resumo resumos resumen resumenes dramatisation condense condensee abrege abregee extrait extraits resumido resumida abreviado abreviada condensado condensada dramatizado dramatizada escenificado escenificada escenificacion radiodrama audioteatro extracto extractos trecho trechos fragmento fragmentos antologia compilacion compilacao coletanea riduzione riduzioni ridotto ridotta condensato condensata abbreviato abbreviata drammatizzazione sceneggiato sceneggiati audiodramma estratto estratti guida scheda schede
    обзор обзоры анализ анализы книги книга рецензия рецензии пересказ пересказы разбор разборы комментарий комментарии конспект конспекты саммари путеводитель справочник учебник пособие тетрадь вопросы ответы экзамен лекция лекции эссе критика биография заметки материалы словарь глоссарий энциклопедия атлас сценарий пьеса радиоспектакль аудиоспектакль пародия фанфик сиквел приквел спинофф
    книжное книжный книжная книжные обозрение обозрения литература литературный литературная литературное критический критическая критическое отзыв отзывы очерк очерки статья статьи реферат сочинение изложение содержание обсуждение аннотация хрестоматия дайджест шпаргалка инсценировка инсценировки звуковая звуковой звуковое драматизация адаптация сокращенный сокращенная сокращенное радиопостановка аудиопостановка сборник фрагмент отрывок
  ].freeze
  UNAMBIGUOUS_COMPOUND_DERIVATIVE_PREFIXES = %w[
    lekture lektuere studien abitur prufungs pruefungs interpretations horspiel hoerspiel
    kompakt zusammenfass inhaltsangab buchbesprech literaturkritik textanalys werkanalys
  ].freeze
  CYRILLIC_DISQUALIFYING_STEMS = %w[
    книжн обозрен реценз критик критич литератур читател аналитич анализ
    комментар пересказ конспект путеводител справочн учебн хрестомат
    аннотац исследован изложен содержан толкова интерпретац обсужден
    реферат сочинен монограф диссертац шпаргалк дайджест саммари
    энциклопед глоссар биограф аудиоспектакл радиоспектакл
    инсцениров драматизац адаптац адаптиров сокращен сокращён спектакл
    радиопостанов аудиопостанов постановк радиотеатр аудиотеатр радиопьес аудиопьес
    звуков аудиодрам радиодрам радиоверс аудиоверс киноверс экранизац новеллизац
    компакт сборник антолог омнибус трилог дилог тетралог
    фрагмент отрывок отрывк ознакомител приложен дополнен бонус
    предислов послеслов разбор кратк рабоч методич экзамен
    викторин кроссворд головолом раскраск настольн ролев
    подкаст интервью лекци семинар дискусс саундтрек музыкальн мюзикл либретт
    фанфик пароди сиквел приквел спиноф компендиум словар
  ].freeze
  FULL_CAST_PHRASES = [ %w[full cast] ].to_set.freeze
  FULL_CAST_COMPACT_WORDS = %w[fullcast].to_set.freeze
  EMPTY_SET = Set.new.freeze
  COMPACT_DISQUALIFYING_PHRASES = DISQUALIFYING_PHRASES.flat_map { |pair|
    joined = pair.join
    singular = if joined.end_with?("ies")
      "#{joined.delete_suffix('ies')}y"
    elsif joined.end_with?("s")
      joined.delete_suffix("s")
    end
    [ joined, singular ].compact
  }.uniq.freeze
  ADAPTATION_DISQUALIFYING_WORDS = %w[
    adapted reimagined parodied summarized summarised
    unofficial unauthorized unauthorised prequel epilogue prologue
    dramatized dramatised dramatization dramatisation
    novelization novelisation novelized novelised retold
    abridgment abridgement condensed condensation condensations shortened simplified commentary analysis
    cliffnotes sparknotes fanfiction soundtrack
    screenplay script stageplay teleplay transcript libretto
    musical opera documentary theatrical theatre theater cinematic broadway
    production recording broadcast performance drama radio podcast interview
    reenactment reenactments reenacted enactment enactments
    rewritten rewrite rewrites pastiche pastiches spoof spoofs
    satire satirical lampoon lampoons mashup mashups remix remixes remixed
    bootleg bootlegs
    movie film album concert symphony ost
    omnibus compendium anthology excerpt preview
    sheet music piano guitar violin cello orchestra orchestral
    instrumental choral vocal arrangement tablature karaoke
    synopsis synopses essay critical criticism critique overview outline
    breakdown trivia quiz quizzes retrospective encyclopedia lexicon
    glossary concordance recap digest plot themes characters lore
    artbook cookbook coloring colouring ending finale finales version
    extract extracts selection selections sampler samplers teaser teasers
    sneak peek highlight highlights outtake outtakes extras
    adaptacion adaptaciones adaptacao adaptacoes radiofonica radiofonico
    radiofonicas radiofonicos radionovela radionovelas radioteatro
    dramatizacion dramatizaciones dramatizacao dramatizada dramatizado
    resumen resumenes resumo sinopsis sinopse guion guiones roteiro parodia
    parodias novelagrafica bandasonora trilhasonora teatral antologia
    compendio historieta historietas quadrinhos partitura partituras
    radiophonique radiophoniques feuilleton bande dessinee bandedessinee
    parodie synthese commentaire anthologie livret
    horspiel horspiele hoerspiel hoerspiele bearbeitung adaption
    dramatisierung zusammenfassung inhaltsangabe lekturehilfe drehbuch
    theaterstuck buhnenfassung filmmusik notenbuch klaviernoten kommentar
    sammelband adattamento adattamenti radiodramma sceneggiatura
    sceneggiato drammatizzazione riassunto sinossi fumetto fumetti
    colonnasonora spartito spartiti commento
    hoorspel hoorspelen bewerking samenvatting toneelstuk toneelbewerking
    bladmuziek stripverhaal stripboek bloemlezing
    horespill radioteater sammendrag sammanfattning bearbetning
    sluchowisko streszczenie adaptacja scenariusz
  ].freeze
  LOCALIZED_PARTIAL_CONTENT_WORDS = %w[
    prologo prologos epilogo epilogos prefacio prefacios apendice apendices
    introduccion introducciones interludio interludios indice indices
    capitulo capitulos contenido contenidos
    muestra muestras amostra amostras avance avances adelanto adelantos
    extracto extractos extrato extratos fragmento fragmentos
    abreviada abreviado abreviadas abreviados resumida resumido condensada condensado
    edicion edicao lectura leitura seleccion selecao incompleta incompleto
    parcial parciales parciais prueba pruebas prova provas gratuito gratuita
    prolog epilog kapitel anhang anhange anhaenge
    vorwort vorworte nachwort nachworte einleitung einleitungen inhalt inhaltsverzeichnis
    auszug auszuge auszuege leseprobe leseproben
    gekurzt gekurzte gekurzter gekurztes gekuerzt gekuerzte gekuerzter gekuerztes
    kurzfassung kurzausgabe lesung lesungen horprobe hoerprobe horproben hoerproben
    probe proben vorschau teilausgabe ausgabe ausgaben auflage auflagen
    bearbeitung bearbeitungen unvollstandig unvollstaendig fassung
    kapittel forord etterord inledning bilaga bilagor
    forkortad forkortet smakprov smakebit smagsprove utdrag uddrag provlasning
    upplaga utgave udgave lasning lesning
    chapitre chapitres annexe annexes avantpropos postface sommaire extrait extraits
    abrege abregee abreges abregees apercu apercus echantillon echantillons
    lecture lectures condense condensee incomplet incomplete partiel partielle
    appendice appendici prefazione postfazione introduzione estratto estratti
    abbreviata abbreviato ridotta ridotto anteprima anteprime campione campioni
    lettura letture edizione edizioni parziale selezione
    hoofdstuk hoofdstukken voorwoord nawoord bijlage bijlagen inleiding inhoud inhoudsopgave fragmenten
    verkort verkorte ingekort ingekorte voorbeeld voorbeelden voorproefje lezing
    editie edities onvolledig onvolledige gedeeltelijk gedeeltelijke selectie
    rozdzial rozdzialy przedmowa poslowie wstep dodatek dodatki fragmenty spis
    skrocona skrocony skrocone probka probki wydanie lektura niekompletna niekompletny
    czesciowa czesciowy
    глава главы пролог эпилог предисловие послесловие приложение приложения
    введение отрывок отрывки фрагмент фрагменты содержание оглавление
    сокращенный сокращенная сокращенное сокращённый сокращённая сокращённое
    образец пробник превью издание чтение
    season seasons folge folgen staffel staffeln saison saisons
    temporada temporadas stagione stagioni seizoen seizoenen
    sasong sasonger sesong sesonger sezon sezony
    episodio episodios episodi aflevering afleveringen avsnitt odcinek odcinki
    сезон сезоны серия серии эпизод эпизоды
  ].freeze
  EXPLICIT_NARRATOR_DISQUALIFYING_WORDS = (
    NON_NARRATOR_CREDIT_WORDS.to_a + COMPACT_DISQUALIFYING_PHRASES + ADAPTATION_DISQUALIFYING_WORDS + LOCALIZED_PARTIAL_CONTENT_WORDS + %w[
      graphicnovel abridged abr abbreviated incomplete partial selected deleted
      snippet snippets fragment fragments demo trial bonus
      clip clips promo promos trailer trailers
      appendix appendices addendum addenda supplement supplements
      foreword forewords preface prefaces introduction introductions afterword afterwords errata
      interlude interludes intermission intermissions contents content toc
      index indices indexes bibliography bibliographies colophon dedication
      acknowledgment acknowledgments acknowledgement acknowledgements frontmatter backmatter
      endnotes footnotes notes postscript postscripts coda codas vignette vignettes
      installment installments instalment instalments segment segments portion portions
      passage passages featurette featurettes intro intros outro outros
      cover covers blurb blurbs backcover frontcover
      boxset bundle chapter chapters section sections episode episodes issue issues dub
    ]
  ).to_set.freeze
  UNLABELED_SUPPLEMENT_DISQUALIFYING_WORDS = %w[
    map maps printable printables poster posters wallpaper wallpapers
    bookmark bookmarks bookplate bookplates worksheet worksheets
    handout handouts flashcard flashcards diagram diagrams blueprint blueprints
    gazetteer gazetteers bestiary bestiaries guidebook guidebooks questions
    supplemental supplementary material materials exercise exercises
    curriculum curricula syllabus syllabi assignment assignments homework coursework
    walkthrough walkthroughs slideshow slides
    classroom classrooms activity activities educator educators tutorial tutorials
    rubric rubrics manual manuals resource resources solution solutions answer answers
    toolkit toolkits practicum drills prompt prompts discussion discussions comprehension
    pedagogy pedagogical instructional reproducible reproducibles enrichment
    assessment assessments evaluation evaluations testprep examprep
    studycard studycards notecard notecards cheat cheats
    vocabulary builder builders training teacher teachers instructor instructors
    grammar phonics spelling pronunciation conjugation dictionary dictionaries thesaurus
    phrasebook phrasebooks coursebook coursebooks textbook textbooks
    certification certifications bootcamp bootcamps masterclass masterclasses
    coaching tutoring mentoring selfstudy homeschool homeschooling literacy numeracy
    learner learners missing corrupt corrupted damaged truncated unfinished uncorrected
    unproofed galley pages practice listening speaking
    roleplaying roleplay roleplays roleplayer roleplayers rpg tabletop rulebook rulebooks sourcebook sourcebooks
    boardgame boardgames cardgame cardgames videogame videogames
    wordsearch wordsearches crossword crosswords sudoku sudokus anagram anagrams acrostic acrostics cryptogram cryptograms wordplay brainteaser brainteasers jigsaw jigsaws puzzle puzzles wordfind wordfinds wordscramble wordscrambles lettersearch numbersearch
    partygame partygames puzzlegame puzzlegames wordgame wordgames triviagame triviagames drinkinggame drinkinggames guessinggame guessinggames memorygame memorygames matchinggame matchinggames escapegame escapegames mysterygame mysterygames strategygame strategygames adventuregame adventuregames familygame familygames dicegame dicegames wargame wargames
    deckbuilder deckbuilding playmat playmats scorecard scorecards scoresheet scoresheets charactersheet charactersheets statblock statblocks playtest playtests gamemaster dungeonmaster campaignguide adventurepath
    mazebook mazebooks stickerbook stickerbooks papercraft papercrafts origami crochet knitting crossstitch embroidery needlepoint scrapbook scrapbooks sketchbook sketchbooks dottodot paintbynumber colorbynumber colourbynumber
    computer console consoles arcade handheld handhelds browser multiplayer singleplayer simulator simulators simulation simulations emulator emulators software firmware playthrough playthroughs speedrun speedruns gaming gamer gamers esports ttrpg mmorpg jrpg larp roguelike roguelikes platformer platformers
    computergame computergames consolegame consolegames mobilegame mobilegames pcgame pcgames arcadegame arcadegames browsergame browsergames onlinegame onlinegames handheldgame handheldgames actiongame actiongames indiegame indiegames retrogame retrogames textgame textgames audiogame audiogames kidsgame kidsgames travelgame travelgames sologame sologames tacticalgame tacticalgames horrorgame horrorgames racinggame racinggames fightinggame fightinggames sportsgame sportsgames survivalgame survivalgames rhythmgame rhythmgames sandboxgame sandboxgames
    memorymatch wordmatch picturematch tilematch cardmatch
    bingo mahjong solitaire scrabble charades pictionary hangman chess checkers domino dominoes checklist checklists logbook logbooks doodle doodles doodling cutout cutouts postcard postcards stationery keepsake keepsakes souvenir souvenirs collectible collectibles figurine figurines plushie plushies cosplay merchandise merch
    click clicker dlc dlcs ova ovas oad oads sfx bgm rom roms apk apks mod mods modpack modpacks addon addons plugin plugins patch patches hotfix hotfixes faq faqs diy ccg tcg lcg fps rts mmo pnp npc npcs sdk wip dvd dvds vhs bluray camrip webrip
    tile tiles matching match matches gameplay minigame minigames playset playsets ruleset rulesets splatbook splatbooks decklist decklists meeple meeples cardstock foldable foldables gacha shooter shooters brawler brawlers metroidvania soulsborne soulslike speedrunner cheatcode cheatcodes expansion expansions
    rules quickstart quickstarts loremaster gmscreen dmscreen corerules basicrules starterrules
    module modules scenario scenarios atlas atlases almanac almanacs handbook handbooks playbook playbooks fieldbook fieldbooks databook databooks factbook factbooks lorebook lorebooks worldbook worldbooks spellbook spellbooks monograph monographs dissertation dissertations chronology chronologies timeline timelines catalog catalogs catalogue catalogues directory directories calendar calendars planner planners notebook notebooks campaignmodule campaignmodules adventuremodule adventuremodules scenariomodule scenariomodules worldatlas mapbook mapbooks referencebook referencebooks companionbook companionbooks
    miniature miniatures dungeoncrawl dungeoncrawls dungeoncrawler dungeoncrawlers hexcrawl hexcrawls pointcrawl pointcrawls battlemap battlemaps playaid playaids gameaid gameaids tiein tieins makingof fanart conceptart coverart soundboard soundboards soundeffect soundeffects ringtone ringtones screensaver screensavers diorama dioramas papermodel papermodels standee standees costume costumes recipe recipes cocktail cocktails
    learning keychain keychains lanyard lanyards bookend bookends bobblehead bobbleheads statuette statuettes plush toys actionfigure actionfigures learningcard learningcards taskcard taskcards triviacard triviacards gamecard gamecards readinggroup readinggroups bookgroup bookgroups studygroup studygroups discussiongroup discussiongroups
    dossier dossiers characterprofile characterprofiles characterdossier characterdossiers readerresponse readerresponses
    takeaway takeaways keytakeaway keytakeaways thematic worldbuilding soundscape soundscapes mixtape mixtapes playlist playlists devotional devotionals affirmation affirmations webinar webinars seminar seminars symposium briefing briefings exegesis deconstruction asmr binaural
    midterm midterms scholarly whitepaper whitepapers pamphlet pamphlets brochure brochures booklet booklets leaflet leaflets newsletter newsletters periodical periodicals editorial editorials exam exams
    debate debates resume resumes comentario comentarios analisis analise analises resena resenas resenha resenhas litteraire litteraires studienfuhrer arbeitsbuch ubungsbuch uebungsbuch rezension rezensionen handbuch kompendium recensione recensioni studiegids werkboek commentaar
    besprechung besprechungen buchbesprechung buchbesprechungen literarisch literarische literarischer literarisches interpretationen studienbuch lehrbuch begleitbuch werkfuhrer werkfuehrer buchkritik lektuerehilfe einfuhrung einfuehrung
    kritik kritiken kompakt literatur literaturkritik kurzfassung kurzfassungen zusammenfassung zusammenfassungen inhaltsangabe inhaltsangaben kommentar kommentare analyse analysen interpretation erlauterung erlaeuterung uberblick ueberblick studienfuehrer lesefuhrer lesefuehrer lesehilfe lernhilfe lekturehilfe worterbuch woerterbuch lexikon
    fassung fassungen bearbeitung bearbeitungen adaption adaptionen inszenierung inszenierungen auszug auszuge auszuege leseprobe leseproben horprobe hoerprobe horproben hoerproben begleiter begleitheft kommentarheft arbeitsheft ubungsheft uebungsheft prufungsheft pruefungsheft interpretationshilfe interpretationshilfen prufungsbuch pruefungsbuch ratgeber leitfaden spickzettel abiturwissen schulwissen pflichtlekture pflichtlektuere gesamtausgabe gesamtausgaben sammelband sammelbande sammelbaende komplettausgabe komplettausgaben lektureschlussel lektuereschluessel losungsschlussel loesungsschluessel antwortschlussel antwortschluessel textschlussel textschluessel interpretationsschlussel interpretationsschluessel
    recensie recensies boekbespreking boekenbespreking bespreking besprekingen samenvatting samenvattingen literair literaire letterkundig letterkundige bewerking bewerkingen verkort verkorte ingekort ingekorte beknopt beknopte luisterspel uittreksel uittreksels leeswijzer leesgids studiewijzer boekverslag boekverslagen
    critica criticas recension recensions chronique chroniques letteratura critico compendio riassunto sintesi sintese resumo resumos resumen resumenes dramatisation condense condensee abrege abregee extrait extraits resumido resumida abreviado abreviada condensado condensada dramatizado dramatizada escenificado escenificada escenificacion radiodrama audioteatro extracto extractos trecho trechos fragmento fragmentos antologia compilacion compilacao coletanea riduzione riduzioni ridotto ridotta condensato condensata abbreviato abbreviata drammatizzazione sceneggiato sceneggiati audiodramma estratto estratti guida scheda schede
    обзор обзоры анализ анализы книги книга рецензия рецензии пересказ пересказы разбор разборы комментарий комментарии конспект конспекты саммари путеводитель справочник учебник пособие тетрадь вопросы ответы экзамен лекция лекции эссе критика биография заметки материалы словарь глоссарий энциклопедия атлас сценарий пьеса радиоспектакль аудиоспектакль пародия фанфик сиквел приквел спинофф
    книжное книжный книжная книжные обозрение обозрения литература литературный литературная литературное критический критическая критическое отзыв отзывы очерк очерки статья статьи реферат сочинение изложение содержание обсуждение аннотация хрестоматия дайджест шпаргалка инсценировка инсценировки звуковая звуковой звуковое драматизация адаптация сокращенный сокращенная сокращенное радиопостановка аудиопостановка сборник фрагмент отрывок
  ].freeze
  SERIES_DISQUALIFYING_WORDS = (
    NON_NARRATOR_CREDIT_WORDS.to_a + COMPACT_DISQUALIFYING_PHRASES + ADAPTATION_DISQUALIFYING_WORDS + UNLABELED_SUPPLEMENT_DISQUALIFYING_WORDS + LOCALIZED_PARTIAL_CONTENT_WORDS + %w[
      study note history bundle boxset box set
      pack book volume collection trilogy duology tetralogy quartet
      sample complete bonus story fan fiction deleted
      text play cast review song track
      chapter chapters section sections episode episodes issue issues
      ep eps ch chap chaps pt pts sec secs
      side sides tape tapes cassette cassettes reel reels seite seiten cara caras lado lados
      lesson lessons lecture lectures scene scenes act acts
      selected partial incomplete abbreviated only snippet snippets
      fragment fragments demo trial clip clips promo promos trailer trailers
      appendix appendices addendum addenda supplement supplements
      foreword forewords preface prefaces introduction introductions afterword afterwords errata
      interlude interludes intermission intermissions contents content toc
      index indices indexes bibliography bibliographies colophon dedication
      acknowledgment acknowledgments acknowledgement acknowledgements frontmatter backmatter
      endnotes footnotes notes postscript postscripts coda codas vignette vignettes
      installment installments instalment instalments segment segments portion portions
      passage passages featurette featurettes intro intros outro outros
      cover covers blurb blurbs backcover frontcover
      cut cuts director directors
      uncut unrated remastered
      edition ed printing reprint revised updated expanded enhanced restored deluxe special
      collector anniversary centenary commemorative definitive pocket kindle retail proper
      repack unabridged abridged unabr abr illustrated illus dub
    ]
  ).to_set.freeze
  SCENE_GROUP_DISQUALIFYING_WORDS = (
    NON_NARRATOR_CREDIT_WORDS.to_a + COMPACT_DISQUALIFYING_PHRASES + ADAPTATION_DISQUALIFYING_WORDS + UNLABELED_SUPPLEMENT_DISQUALIFYING_WORDS + LOCALIZED_PARTIAL_CONTENT_WORDS + %w[
      study bundle bundles boxset boxsets boxedset collection collections
      trilogy trilogies duology duologies tetralogy tetralogies quartet quartets pentalogy hexalogy heptalogy octology
      multipack megapack
      sample bonus fan fiction deleted
      play cast song track cut cuts director directors
      chapter chapters section sections episode episodes issue issues
      ep eps chap chaps pts sec secs
      side sides tape tapes cassette cassettes reel reels seite seiten cara caras lado lados
      selected partial incomplete abbreviated snippet snippets
      fragment fragments demo trial clip clips promo promos trailer trailers
      appendix appendices addendum addenda supplement supplements
      foreword forewords preface prefaces introduction introductions afterword afterwords errata
      interlude interludes intermission intermissions contents content toc
      index indices indexes bibliography bibliographies colophon dedication
      acknowledgment acknowledgments acknowledgement acknowledgements frontmatter backmatter
      endnotes footnotes notes postscript postscripts coda codas vignette vignettes
      installment installments instalment instalments segment segments portion portions
      passage passages featurette featurettes intro intros outro outros
      cover covers blurb blurbs backcover frontcover
      abridged abr dub chaptered
    ]
  ).to_set.freeze
  NON_COMIC_DISQUALIFYING_WORDS = %w[comic manga graphic graphicnovel].to_set.freeze
  NON_BARE_NARRATOR_WORDS = (
    SERIES_DISQUALIFYING_WORDS.to_a + %w[
      new modern full extended tales saga score scores
      unexpected forgotten hidden forbidden untold secret secrets missing vanished abandoned
      cursed shattered broken fallen twisted wicked endless infinite eternal ultimate official original classic
      journey journeys adventure adventures quest quests chronicle chronicles legend legends myth myths
      odyssey voyage voyages expedition expeditions desolation awakening reckoning redemption resurrection
      revelation revelations prophecy prophecies legacy destiny origin origins beginning beginnings
      aftermath betrayal conspiracy mystery mysteries kingdom kingdoms empire empires realm realms
      diary diaries journal journals memoir memoirs manifesto handbook guidebook playbook blueprint roadmap
      almanac primer treasury essays poems poetry confessions reflections meditations conversations
      memories visions echoes fellowship cycle universe chronology novels books works
      novella novellas novelette novelettes novel pieces piece tale stories plays scripts
      fable fables writing writings poetry fiction nonfiction prose drama verse verses lyrics folklore rites
      excerpt excerpts material materials included including
      anthologies compendiums omnibuses
      game games search searches party parties dice sticker stickers
      recipe recipes cocktail cocktails calendar calendars planner planners notebook notebooks
      memory match matches matching vision echo poem confession reflection meditation conversation
      challenge challenges contest contests tournament tournaments campaign campaigns scenario scenarios
      expansion expansions module modules kit kits token tokens tile tiles deck decks
      scramble scrambles jumble jumbles riddle riddles maze mazes scavenger
      mobile online offline virtual interactive hardware costume costumes replica replicas
      timeline timelines tracker trackers gift gifts joke jokes quote quotes fact facts
      reading group groups cards figure figures
      character profile profiles dossier dossiers reader readers response responses
      review reviews report reports study studies summary summaries companion companions
      overview overviews breakdown breakdowns commentary commentaries criticism critique critiques
      guide guides notes discussion discussions talk talks listener listeners
      theme themes motif motifs symbol symbols symbolism literary biography biographies bio bios
      takeaway takeaways thematic exploration explorations insight insights concept concepts
      briefing briefings context contexts perspective perspectives interpretation interpretations
      explanation explanations examination examinations investigation investigations
      dissection dissections deconstruction deconstructions appreciation exegesis hermeneutics
      worldbuilding narrative narratives storytelling allegory metaphor metaphors irony
      foreshadowing imagery rhetoric discourse treatise symposium colloquium seminar workshop
      webinar panel roundtable forum salon club circle society association foundation
      institute academy university college school class course unit topic topics subject subjects
      speech speeches sermon sermons homily devotional devotionals affirmation affirmations
      hypnosis guided mindfulness relaxation sleep asmr binaural ambient soundscape soundscapes
      playlist playlists mixtape mixtapes
      article articles paper papers academic research abstract abstracts bulletin bulletins
      magazine magazines column columns test tests mock packet packets faculty student students
      class classes course courses
      brief briefs detaille detaillee detailles detaillees literario literaria literarios literarias
      guia guias estudio estudios estudo estudos ensayo ensayos ensaio ensaios etude etudes
      fiche fiches cahier cahiers reponses biographie glossaire encyclopedie letterario letteraria
      analisi saggio saggi quaderno esercizi domande risposte glossario manuale manuali
      riassunti dettagliato dettagliata samenvattingen oefeningen vragen antwoorden handboek
      краткий краткое краткая рабочая тест тесты дневник карта карты продолжение
    ]
  ).to_set.freeze
  NAME_PARTICLES = %w[de del della da di du la le van von der den ter st st. ste ste.].to_set.freeze
  BRACKETED_HEX_HASH = /[\(\[]\s*(?<hash>[0-9a-f]{6,40})\s*[\)\]]/i
  EXACT_BRACKETED_HEX_HASH = /\A[\(\[]\s*(?<hash>[0-9a-f]{6,40})\s*[\)\]]\z/i
  STANDARD_CHECKSUM_LENGTHS = [ 8, 32, 40 ].to_set.freeze
  WRAPPER_BOUNDARY_SEPARATORS = /[\s"'“”‘’._\-\u2010-\u2015\u2212]+\z/
  WRAPPER_TRAILER_SEPARATORS = /[\s"'“”‘’._\-\u2010-\u2015\u2212,;\/\u2215\u2044\u2571\u29F8|]+\z/
  UNBRACKETED_TRAILER_WORD_TAIL = /(?<=[\s._])(?<word>[[:alpha:]][[:alnum:]]*)\z/
  UNBRACKETED_TRAILER_META_TAIL = /(?<=[\s._])(?<meta>(?:(?<range_low>\p{Nd}{2,4})-(?<range_high>\p{Nd}{2,4})|\p{Nd}{2,4})\s*kbps|tri-audio|quad[\s.]audio|\d{1,3}(?:[.,]\d\d?)?[\s._\-\u2010-\u2015\u2212]+(?:cds?|discs?|hours?|hrs?|mins?|minutes?|files?)|1[4-9]\d{2}|20\d{2})\z/i
  UNBRACKETED_AUDIO_STRUCTURE_TAIL = /(?<=[\s._])(?<meta>(?:single|one|multi)[\s\-_]?file|\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?)\z/i
  UNBRACKETED_CODEC_BITRATE_TAIL = /
    (?<=[\s_]|[\)\]]\.)
    (?<meta>
      (?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|alac|vbr|cbr)[\s._\-\u2010-\u2015]+(?<rate_b>\p{Nd}{2,3})
      |
      (?<rate_a>\p{Nd}{2,3})[\s._\-\u2010-\u2015]+(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|alac|vbr|cbr)
    )
    \z
  /ix
  UNBRACKETED_TRAILER_WORDS = (
    ReleaseParserService.language_tokens + %w[
      multi dual retail proper repack unabridged unabr vbr chaptered illus illustrated
      audio audiobook ebook epub pdf mobi azw azw3 fb2 m4a m4b mp3 flac wav alac
    ]
  ).to_set.freeze
  UNBRACKETED_CASE_SENSITIVE_TRAILER_WORDS = %w[DL ML].to_set.freeze
  SINGLE_TRAILING_USENET_SUFFIX = /-(?:xpost|postbot|obfuscated|scrambled|asrequested)\z/i
  EDITION_NOTE_SPELLED_ORDINAL = "(?:first|second|third|fourth|fifth|sixth|seventh|eighth|ninth|tenth|eleventh|twelfth|thirteenth|fourteenth|fifteenth|sixteenth|seventeenth|eighteenth|nineteenth|twentieth|twenty-?fifth|thirtieth|fortieth|fiftieth|sixtieth|seventieth|seventy-?fifth|eightieth|ninetieth|hundredth)"
  EDITION_NOTE_ADJECTIVE = "(?:collector['’]?s?|centenary|commemorative|definitive|pocket|kindle|uk|us|revised|updated|expanded|enhanced|restored|deluxe|special|illustrated|illus\\.?|an+iversa?r?y|anniv\\.?|#{EDITION_NOTE_SPELLED_ORDINAL})"
  EDITION_NOTE_REVISED_PAIR_WORD = "(?:revised|updated|expanded|enhanced|illustrated|illus\\.?|restored)"
  ORDINAL_EDITION_NOTE = /
    (?<![[:alnum:]])
    (?<number>\d{1,3})(?<suffix>st|nd|rd|th)
    (?:(?:[\s._-]+(?:(?:and|&)[\s._-]+)?|,\s*(?:(?:and|&)\s+)?)#{EDITION_NOTE_ADJECTIVE}){0,3}
    [\s._-]+
    (?:an+iversa?r?y|anniv\.?|edition|ed\.?|printing)
    (?![[:alnum:]])
  /ix
  BRACKETED_EDITION_NOTE = /
    [\(\[][\s,;]*
    (?:
      #{EDITION_NOTE_ADJECTIVE}
      (?:(?:\s+(?:and|&)\s+|,\s*(?:(?:and|&)\s+)?|\s+)#{EDITION_NOTE_ADJECTIVE}){0,3}
      \s+(?:edition|ed\.?|printing)
      |
      #{EDITION_NOTE_REVISED_PAIR_WORD}
      \s+(?:and|&)\s+
      #{EDITION_NOTE_REVISED_PAIR_WORD}
    )
    [\s,;]*[\)\]]
  /ix
  BRACKETED_ILLUSTRATOR_CREDIT = /
    [\(\[]\s*
    (?:illustrated|illus\.?)\s+by\s+
    (?<names>#{NARRATOR_NAME_WORD}(?:(?:\s+(?:&\s+)?|,\s*)#{NARRATOR_NAME_WORD}){1,7})
    \s*[\)\]]
  /ix
  BRACKETED_INLINE_ILLUSTRATOR_CREDIT = /
    (?<lead>[\(\[]\s*|[,;]\s*|\s+[-–—]\s+)
    (?<credit>
      (?:illustrated|illus\.?)\s+by\s+
      (?<names>#{NARRATOR_NAME_WORD}(?:(?:\s+(?:&\s+)?|,\s*)#{NARRATOR_NAME_WORD}){1,7})
    )
    (?<tail>\s*[,;]\s*|\s+[-–—]\s+|\s*[\)\]])
  /ix
  ILLUSTRATOR_NAME_TOKEN = /(?:[[:alpha:]]-[[:alpha:]]|[[:alpha:]][[:alpha:]'’‘]*(?:-[[:alpha:]'’‘][[:alpha:]'’‘]+)*)/i
  ILLUSTRATOR_BOUNDARY_CI_WORDS = (
    RELEASE_NOISE_WORDS +
    ReleaseParserService::LANGUAGE_PATTERNS.each_with_object([]) do |config, tokens|
      pattern = config[:pattern]
      source = pattern.source
      next unless pattern.casefold?
      next if source.start_with?("\\[", "\\(", "\\.") || source.include?("[\\[(]") || source.include?("\\.") || source.include?("-")

      source.gsub(/\\./, " ").gsub(/\[[^\]]*\]/, " ").scan(/[[:alpha:]][[:alnum:]]+/).each do |token|
        tokens << token.downcase
        tokens << ActiveSupport::Inflector.transliterate(token).downcase
      end
    end
  ).uniq.sort_by { |word| -word.length }.map { |word| Regexp.escape(word) }.join("|")
  ILLUSTRATOR_BOUNDARY_CS_WORDS = ReleaseParserService::LANGUAGE_PATTERNS.each_with_object([]) do |config, tokens|
    pattern = config[:pattern]
    source = pattern.source
    next if pattern.casefold?
    next if source.start_with?("\\[", "\\(", "\\.") || source.include?("[\\[(]")

    tokens.concat(source.gsub(/\\./, " ").gsub(/\[[^\]]*\]/, " ").scan(/[[:alpha:]][[:alnum:]]+/))
  end.uniq.sort_by { |word| -word.length }.map { |word| Regexp.escape(word) }.join("|")
  ILLUSTRATOR_BOUNDARY = /
    (?:\s*\z|\s*[\(\[\)\],;]|\s+[-–—]\s+|-(?:xpost|postbot|obfuscated|scrambled|asrequested)(?![[:alnum:]])|[\s._-]+(?:1[4-9]\d{2}|20\d{2})(?![[:alnum:]])|[\s._-]+\d{1,3}(?:st|nd|rd|th)(?![[:alnum:]])|[\s._-]+(?:(?i:#{ILLUSTRATOR_BOUNDARY_CI_WORDS})|(?-i:#{ILLUSTRATOR_BOUNDARY_CS_WORDS}))(?![[:alnum:]]))
  /x
  UNBRACKETED_ILLUSTRATOR_CREDIT = /
    (?<![[:alnum:]])
    (?<credit>
      (?:illustrated|illus\.?)
      [\s._]+by[\s._]+
      (?<names>#{ILLUSTRATOR_NAME_TOKEN}(?:(?:[\s._]+|\s*&\s*)#{ILLUSTRATOR_NAME_TOKEN}){1,7}?)
    )
    (?<boundary>#{ILLUSTRATOR_BOUNDARY})
  /ix
  SOURCE_SPAN_APOSTROPHES = "'`´’‘\u201B\u2032\u02BB\u02BC\uFF07\uFF40\u1FEF"
  APOSTROPHE_CHAR_PATTERN = /[#{SOURCE_SPAN_APOSTROPHES}]+/
  AUTHOR_CREDIT_APOSTROPHE_CHARS = SOURCE_SPAN_APOSTROPHES.chars.to_set.freeze
  AUTHOR_CREDIT_LETTER_OR_DIGIT = /\A[\p{L}\p{N}\p{M}]\z/
  SOURCE_SPAN_JOINERS = "#{SOURCE_SPAN_APOSTROPHES}\"\uFF02\u200D"
  SOURCE_SPAN_TOKEN = /[\p{L}\p{N}][\p{L}\p{N}\p{M}]*(?:[#{SOURCE_SPAN_JOINERS}]+[\p{L}\p{N}][\p{L}\p{N}\p{M}]*)*/
  SOURCE_SPAN_STRIPPED_TOKEN = /[^\s_]+/
  SOURCE_SPAN_SPLIT_TOKEN = /[\p{L}\p{N}&&[^#{SOURCE_SPAN_APOSTROPHES}]][\p{L}\p{N}\p{M}&&[^#{SOURCE_SPAN_APOSTROPHES}]]*(?:["\uFF02\u200D]+[\p{L}\p{N}&&[^#{SOURCE_SPAN_APOSTROPHES}]][\p{L}\p{N}\p{M}&&[^#{SOURCE_SPAN_APOSTROPHES}]]*)*/
  SERIES_TAG_WORD = /[[:alpha:]][[:alpha:]\p{M}'’‘]*(?:-[[:alpha:]\p{M}'’‘]+)*/i
  BRACKETED_SERIES_TAG = /
    \[\s*
    (?<series>#{SERIES_TAG_WORD}(?:\s+#{SERIES_TAG_WORD}){0,5})
    (?:\s+\#?|\s*\#\s*)
    (?<index>\p{Nd}{1,3}(?:\.\p{Nd}+)?)
    \s*\]
  /ix
  BARE_NARRATOR_NAME_WORD = /(?:[[:alpha:]][\-\u2010\u2011][[:alpha:]]|[[:alpha:]][[:alpha:].'`´’‘\u201B\u2032\uFF07]*(?:[\-\u2010\u2011][[:alpha:].'`´’‘\u201B\u2032\uFF07][[:alpha:].'`´’‘\u201B\u2032\uFF07]+)*)/i
  BARE_BRACKETED_NARRATOR_TAG = /
    \[\s*
    (?<names>#{BARE_NARRATOR_NAME_WORD}(?:\s+#{BARE_NARRATOR_NAME_WORD}){1,4})
    \s*\]
  /ix
  ABRIDGED_MARKER = /(?<![[:alnum:]])(?:abridged|abr)(?![[:alnum:]])/i
  UNABRIDGED_SPLIT_PREFIX = /(?<![[:alnum:]])un[\-\u200D](?=a[\-\u200D]?br)/i
  SERIES_POSITION_SEPARATOR = /[\s._\-\u2010-\u2015\u2212,:#\(\[\)\]]*/
  SERIES_GAP_INTER_SEPARATOR = /[\s._\-\u2010-\u2015\u2212,:#\)\]]*/
  SERIES_GAP_BRACKET_SEGMENT = /\([^()]{1,64}\)|\[[^\[\]]{1,64}\]/
  SERIES_GAP_FORBIDDEN_SEP = /(?:->|=>|[;\/#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}\u2215\u2044\u2571\u29F8])/
  SERIES_GAP_METADATA_WORD = /[\p{L}\p{N}][\p{L}\p{M}\p{N}]*/
  INLINE_SERIES_NUMBER_SEPARATOR = /[\s._\-\u2010-\u2015\u2212,:;#]*/
  LOCALIZED_SEQUENCE_PLURALS = %w[
    bände baende bänden baenden bande teile teils teilen bücher buecher büchern buechern buchs bucher
    tomi parti libri volúmenes volumenes volumi capítulos capitulos capítulo capitulo capitoli capitolo
    delen boeken banden stukken
    томы тома томов части частей книги книг выпуски выпусков
  ].freeze
  COMPACT_SEQUENCE_PREFIXES = (
    %w[
      volumen volumes volume vols vol
      parties partie partes parte parts part
      chapters chapter
      books book
      tomes tome tomos tomo
      bands band teil buch
      livres livre libros libro livros livro
      deel boek
      discs disc disks disk cds cd files file tracks track
      sides side tapes tape cassettes cassette reels reel
      seasons season episodes episode folge folgen staffel staffeln
      saisons saison temporadas temporada episodios episodio
    ] + LOCALIZED_SEQUENCE_PLURALS.select(&:ascii_only?)
  ).uniq.sort_by { |prefix| -prefix.bytesize }.freeze
  SEQUENCE_MARKER_WORDS_SET = (
    SequenceMarker::MARKER_WORDS + COMPACT_SEQUENCE_PREFIXES + LOCALIZED_SEQUENCE_PLURALS + %w[t]
  ).to_set.freeze
  CARDINAL_ONES = %w[one two three four five six seven eight nine].freeze
  CARDINAL_TEENS = %w[ten eleven twelve thirteen fourteen fifteen sixteen seventeen eighteen nineteen].freeze
  CARDINAL_TENS = %w[twenty thirty forty fifty sixty seventy eighty ninety].freeze
  ENGLISH_CARDINAL_WORDS = (
    CARDINAL_ONES + CARDINAL_TEENS + CARDINAL_TENS +
    CARDINAL_TENS.product(CARDINAL_ONES).map(&:join)
  ).to_set.freeze
  ENGLISH_CARDINAL_ALTERNATION = (
    CARDINAL_TENS.product(CARDINAL_ONES).flat_map { |tens, ones| [ "#{tens}-#{ones}", "#{tens}#{ones}" ] } +
    CARDINAL_TENS + CARDINAL_TEENS + CARDINAL_ONES
  ).sort_by { |word| -word.length }.join("|").freeze
  COMPACT_REVISION_SUFFIX = /(?:ver|rev|v|r)\d+\z/
  COMPACT_REVISION_PREFIX = /\A(?:ver|rev|v|r)\d+/
  COMPACT_BITRATE_UNIT = /(?:kbps|khz|bit|k)\z/
  COMPACT_HZ_UNIT = /(?<!k)hz\z/
  COMPACT_DECIMAL_KHZ_3 = /\d{3}k\d{1,2}(?:hz)?\z/
  COMPACT_DECIMAL_KHZ_2 = /\d{2}k\d{1,2}(?:hz)?\z/
  COMPACT_BITRATE_PREFIX = /\A(?:\d{4,6}hz|\d{2,3}k\d{1,2}(?:hz)?|\d{2,3}(?:kbps|khz|bit|k))/
  COMPACT_DIGITS_SUFFIX = /\d+\z/
  COMPACT_LIST_CONNECTORS = %w[through hasta thru and plus with von bis und sur van tot del of to de di do et en y e a].freeze
  COMPACT_REPEATED_UNIT_PREFIXES = (
    COMPACT_SEQUENCE_PREFIXES +
    %w[
      novels novel stories story tales tale issues issue
      chaps chap secs sec bks bk pts pt eps ep ch
    ]
  ).uniq.sort_by { |w| -w.bytesize }.freeze
  COMPACT_LETTERED_UNIT_PATTERNS = [
    /\Aside[a-z]/,
    /\Adisc[a-np-rt-z]/,
    /\Adisk[a-rt-z]/,
    /\Atape[a-z]/,
    /\Acassette[a-z]/,
    /\Areel[a-z]/,
    /\Apart[a-rt-xz]/,
    /\Apt[a-z]/,
    /\Acd[a-rt-z]/
  ].freeze
  COMPACT_ABBREV_LETTERED_UNIT = /\A(?:side[a-z]|disc[a-np-rt-z]|disk[a-rt-z]|tape[a-z]|cassette[a-z]|reel[a-z]|part[a-rt-xz]|cd[a-rt-z])\z/
  COMPACT_ABBREV_SE_HEAD = /\As\d{1,3}/
  COMPACT_ABBREV_SE_PART = /e\d{1,4}/
  COMPACT_ABBREV_SEQ_HEAD = /\A(?:s|e|eps?|ch(?:aps?)?|pts?|secs?|bks?)\d+/
  COMPACT_ABBREV_SEQ_STEP = /(?:through|hasta|thru|and|plus|with|von|bis|und|sur|van|tot|del|of|to|de|di|do|et|en|y|e|a)(?:eps?|ch(?:aps?)?|pts?|secs?|bks?|books?|vols?|parts?)?\d+/
  COMPACT_SINGLE_LARGE_ROMAN = %w[l c d m cd dc].to_set.freeze
  COMPACT_STRICT_UPPER_ROMAN = %w[
    II III VII VIII IX XI XII XIII XIV XV XVI XVII XVIII XIX XX
    XXI XXII XXIII XXIV XXV XXVI XXVII XXVIII XXIX XXX
    XXXI XXXII XXXIII XXXIV XXXV XXXVI XXXVII XXXVIII XXXIX
    XLI XLII XLIII XLIV XLV XLVI XLVII XLVIII XLIX
  ].to_set.freeze
  COMPACT_UNAMBIGUOUS_UPPER_ROMAN = (COMPACT_STRICT_UPPER_ROMAN + %w[IV VI XL]).freeze
  COMPACT_UPPER_ROMAN_WORD_EXCLUSIONS = %w[
    video videos vintage vinyl visual vision visions victory victorious viking vikings
    violin vital vivid visit visitor visitors viper vigor virtue virtuous virus vista vixen
    villa village villain violet virtual visible vibrant vicious victim victims victorian
    view views viewer vigil vigilant vignette vine vines vineyard violence violent virgin
    virgins visa viscount visor vitality ivory ivories ivy
    vibe vibes vice vices vial vials vicar vicars vandal vandals vandalism
    vault vaults voice voices verse verses value values valid vanguard venture ventures
    velvet vortex voyage voyages
    verso voyager voyagers verge veritas verve vertigo valiant valkyrie
    vampire vampires vanity variety various vector vectors vehicle velocity
    vendetta venice venom venus verdict vermilion vermont vertex vertical
    vesper vessel vestige veteran viceroy victor victoria vienna vignettes
    vigorous villages villains villas vinegar violets vipers virgo viridian
    virtues viruses visage visions vistas visuals vitamins vividly vixens
    vocal vocals vocation vogue volatile volcano volley voltage voltaire
    volunteer voodoo vorpal vortices voter voters voucher vulcan vulgar vulture vultures
    index info ink inn indie inside insider insight island islands image images
    icon icons idea ideas intro inner xray xrays
    illustration illustrations illustrator illustrators illusion illusions
    important international imperial imprint
    xray xrays xpost xvid xml xhtml xmas
  ].to_set.freeze
  COMPACT_UPPER_ROMAN_COMPOUND_PREFIXES_BY_BYTE = COMPACT_UPPER_ROMAN_WORD_EXCLUSIONS
    .select { |word| word.bytesize >= 5 || (word.start_with?("x") && word.bytesize >= 4) }
    .group_by { |word| word.getbyte(0) }
    .transform_values { |words| words.sort_by { |w| -w.bytesize }.freeze }
    .freeze
  COMPACT_PUBLISHER_OR_GROUP_TAILS = %w[
    press books book publishing pub publisher publishers house club group team crew
    enabled edition editions audio audiobooks audiobook ebooks ebook digital retail
    rip rips release releases library imprint class classic classics collection tower
  ].to_set.freeze
  COMPACT_PUBLISHER_OR_GROUP_TAILS_DESC = COMPACT_PUBLISHER_OR_GROUP_TAILS.sort_by { |w| -w.bytesize }.freeze
  COMPACT_SINGLE_I_PREFIX_EXCLUSIONS = %w[
    isbn issn important international imperial illustrated illustrations illustrator
  ].freeze
  COMPACT_STRONG_UPPER_ROMAN_UNITS = %w[
    book books bk bks volume volumes vol vols tome tomes tomo tomos
    livre livres libro libros livro livros
  ].to_set.freeze
  COMPACT_SINGLE_LOWER_ROMAN_PARTIAL_UNITS = %w[
    chapter chapters episode episodes season seasons
  ].to_set.freeze
  COMPACT_STRONG_UPPER_ROMAN_UNITS_BY_BYTE = {
    98 => %w[books book bks bk],
    108 => %w[livres livre libros libro livros livro],
    116 => %w[tomes tome tomos tomo],
    118 => %w[volumes volume vols vol]
  }.freeze
  COMPACT_CARDINAL_WORD_CONTINUATIONS = %w[
    oneness onerous twofold threefold fourfold fivefold
    tennis tent tents tender tension tenet tenor tenant tend tense
  ].to_set.freeze
  COMPACT_AMBIGUOUS_RANGE_CONNECTORS = %w[de en di do et sur].to_set.freeze
  COMPACT_NAMED_LIST_CONNECTORS = %w[and plus with und och oraz].to_set.freeze
  COMPACT_EMBEDDED_ALPHA_CONNECTORS = %w[through thru plus with and to].freeze
  COMPACT_EMBEDDED_ALPHA_CONNECTOR_HINT = /through|thru|plus|with|and|to/
  COMPACT_EMBEDDED_ROMAN_PREFIX_ENDS = %w[viii vii iii xii xiii xiv xvi xvii xviii xix iv vi ix xi xv xx ii i v x].freeze
  COMPACT_CARDINAL_ONE_WHOLE_WORDS = %w[
    alone stone phone clone drone shone prone scone throne provolone
  ].to_set.freeze
  COMPACT_CONNECTOR_WHOLE_WORDS = %w[
    android androids plush plushie without within withdraw withdrawn withhold withstand wither withers
  ].to_set.freeze
  USENET_SUBJECT_FILE_INDEX = /\A\s*\[\s*\p{Nd}{1,3}\s*\/\s*\p{Nd}{1,3}\s*\]\s*[-\u2010-\u2015\u2212]\s*(?<quote>["“'‘])/
  USENET_CLOSING_QUOTES = { '"' => '"', "“" => "”", "'" => "'", "‘" => "’" }.freeze
  USENET_YENC_SUFFIX = /\Ayenc(?:\s|\z)/i
  SPLIT_POSITION_RATIO = /
    (?<![[:alnum:]\/\u2215\u2044\u2571\u29F8])
    (?:
      (?<part>\p{Nd}{1,6})[\s._\-\u2010-\u2015\u2212]+(?:of|de|van|von|sur|di)[\s._\-\u2010-\u2015\u2212]+(?<total>\p{Nd}{1,6})
      |
      (?<slash_part>\p{Nd}{1,3})\s*[\/\u2215\u2044\u2571\u29F8]\s*(?<slash_total>\p{Nd}{1,3})
    )
    (?![[:alnum:]\/\u2215\u2044\u2571\u29F8])
  /ix
  BRACKETED_DATE_SPAN = /
    [\(\[]\s*
    (?:
      (?<y1>\p{Nd}{4})[\-.\/](?<m1>\p{Nd}{1,2})(?:[\-.\/](?<d1>\p{Nd}\p{Nd}?))?
      |
      (?<a2>\p{Nd}{1,2})[\-.\/](?<b2>\p{Nd}{1,2})[\-.\/](?<y2>\p{Nd}{4})
      |
      (?<m3>\p{Nd}{1,2})[\-.\/](?<y3>\p{Nd}{4})
    )
    \s*[\)\]]
  /x
  BRACKETED_HYPHENATED_ISBN = /[\(\[]\s*\p{Nd}+(?:-\p{Nd}+){1,3}-(?:\p{Nd}+|[Xx])\s*[\)\]]/
  BRACKETED_ANY_ISBN = /[\(\[]\s*(?<isbn>(?:\p{Nd}{13}|\p{Nd}{9}(?:\p{Nd}|[Xx])|\p{Nd}+(?:-\p{Nd}+){1,3}-(?:\p{Nd}+|[Xx])))\s*[\)\]]/
  EBOOK_FORMAT_COMPANION_TOKENS = %w[epub pdf mobi azw azw3 fb2].to_set.freeze
  EBOOK_FORMAT_LIST_TOKENS = (EBOOK_FORMAT_COMPANION_TOKENS | %w[lit]).freeze
  BRACKETED_VIP_TAG = /\[\s*VIP\s*\]/i
  VIP_QUALIFIED_NOUN_AFTER = /\A[\s._:;,\/|\-\u2010-\u2015\u2212]*(?:editions?|printing|reprint|volumes?|novels?)(?![[:alnum:]])/i
  BRACKETED_EBOOK_LIT_SEGMENT = /(?<open>[\(\[])(?<inner>[^\[\]\(\)]+)(?<close>[\)\]])/
  BRACKETED_EBOOK_SECTION_SPLIT = /([\/|])/
  BRACKETED_EBOOK_WORD_TOKEN = /[[:alnum:]]+/
  EBOOK_LIT_TOKEN = /(?<![[:alnum:]])\.?lit(?![[:alnum:]])/i
  STANDALONE_LIT_SECTION = /\A\s*\.?lit\s*\z/i
  QUANTITY_BRACKETED_BETWEEN = /\A[\s._\-\u2010-\u2015\u2212,:;#]*[\)\]][\s._\-\u2010-\u2015\u2212~→|&+,;]*(?:(?<![[:alnum:]])(?:to|through|thru|bis|hasta|and|und|et|en|y|e|a)(?![[:alnum:]])[\s._\-\u2010-\u2015\u2212~→|&+,;]*)?(?:[\(\[][\s._\-\u2010-\u2015\u2212,:;#]*)?\z/i
  QUANTITY_RANGE_BETWEEN = /\A(?:[\s._]*[\-\u2010-\u2015\u2212~→|&+,;][\s._\-\u2010-\u2015\u2212~→|&+,;\(\[]*|[\s._,;:\-\u2010-\u2015\u2212]*(?<![[:alnum:]])(?:to|through|thru|bis|hasta|and|und|et|en|y|e|a)(?![[:alnum:]])[\s._\-\u2010-\u2015\u2212~→|&+,;\(\[]*)\z/i
  QUANTITY_RANGE_SEPARATOR_ONLY = /[\-\u2010-\u2015\u2212~→|&+]|(?<![[:alnum:]])(?:to|through|thru|bis|hasta|and|und|et|en|y|e|a)(?![[:alnum:]])/i
  SERIES_STANDALONE_BRACKET_OPEN = /[\(\[][\s._\-\u2010-\u2015\u2212,:;#]*(?:volume[\s._\-\u2010-\u2015\u2212,:;#]+)?\z/i
  BRACKETED_NUMBER_OPEN = /[\(\[][\s._\-\u2010-\u2015\u2212,:;#]*\z/
  NUMBER_RANGE_OR_LIST_BEFORE_TAG = /
    (?:
      [\(\[][\s._\-\u2010-\u2015\u2212,:;#]*(?:(?<num_b>\p{Nd}+)|(?<roman_b>xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii|i))[\s._\-\u2010-\u2015\u2212,:;#]*[\)\]]
      [\s._,;:]*
      (?:[\-\u2010-\u2015\u2212~→|&+\/\u2215\u2044\u2571\u29F8]+|(?<![[:alnum:]])(?:to|through|thru|bis|hasta|and|und|et|en|y|e|a|of)(?![[:alnum:]]))
      [\s._,;:\-\u2010-\u2015\u2212~→|&+\/\u2215\u2044\u2571\u29F8\(\[]*
      |
      (?<![[:alnum:]])(?:(?<num>\p{Nd}+)|(?<roman>xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii|i))
      (?:
        [\s._]*[\-\u2010-\u2015\u2212~→|&+,;\/\u2215\u2044\u2571\u29F8][\s._,;:~\-\u2010-\u2015\u2212→|&+\/\u2215\u2044\u2571\u29F8\(\[]*
        |
        [\s._,;:\-\u2010-\u2015\u2212]+(?:to|through|thru|bis|hasta|and|und|et|en|y|e|a|of)[\s._\(\[]+
      )
    )\z
  /ix
  STANDALONE_DURATION_OR_BITRATE = /
    (?<![[:alnum:]])
    (?:
      (?:(?<comma_whole>\p{Nd}{1,4}),\p{Nd}\p{Nd}?|\p{Nd}{1,4}(?:\.\p{Nd}\p{Nd}?)?)
      [\s._\-\u2010-\u2015\u2212]*
      (?:hours?|hrs?|mins?|minutes?|k?hz)
      |
      \p{Nd}{1,4}[\s._\-\u2010-\u2015\u2212]*(?:kbps|kb\/s|bits?)
    )
    (?![[:alnum:]])
  /ix
  SPLIT_MEDIA_UNIT_LABEL = /
    (?<![[:alnum:]])
    (?<unit>(?:disc|disk|cd|file|track|side|tape|cassette|reel|part|book|vol|volume|tome|band|buch|chapter|section|episode|ep|chap|pt|sec|disque|disco|fichier|archivo|parte|teil|deel|capitulo|capítulo|partie)s?)
    (?<sep>[\s._\-\u2010-\u2015\u2212,:;#\/\u2215\u2044\u2571\u29F8\(\[\)\]]+)
    (?<value>\p{Nd}{1,6}|#{ENGLISH_CARDINAL_ALTERNATION}|[ivxlcdm]+|[A-Za-z])
    (?![[:alnum:]])
  /ix
  RECORDED_SERIES_POSITION_SYMBOL_CONT = /(?:[\s._\-\u2010-\u2015\u2212,:;\/\u2215\u2044\u2571\u29F8\)\]#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}]*(?<sep>[\-\u2010-\u2015\u2212,:;\/\u2215\u2044\u2571\u29F8#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}]|->|=>)[\s._\-\u2010-\u2015\u2212,:;#\(\[]*|(?<sep>\s+))(?<val>\p{Nd}+|(?:xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii|i|#{ENGLISH_CARDINAL_ALTERNATION})(?![[:alnum:]]))/i
  RECORDED_SERIES_POSITION_WORD_CONT = /[\s._\-\u2010-\u2015\u2212,:;\)\]]+(?<sep>\p{L}[\p{L}\p{M}]*)[\s._\-\u2010-\u2015\u2212,:;#\(\[]+(?<val>\p{Nd}+|(?:xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii|i|#{ENGLISH_CARDINAL_ALTERNATION})(?![[:alnum:]]))/i
  RECORDED_SERIES_RANGE_CONNECTORS = %w[
    and or to thru through of de von van sur di bis hasta und et en y e a tot del do ou oder o og och oraz til till ate al au aux
  ].to_set.freeze
  TRAILING_BRACKET_YEAR_SEPARATORS = /[\s._\-\u2010-\u2015\u2212,:;#\/\u2215\u2044\u2571\u29F8\(\[\)\]]+\z/
  SPLIT_UNIT_WORD_AT_END = /(?<![[:alnum:]])(?:disc|disk|cd|file|track|side|tape|cassette|reel|part|book|vol|volume|tome|band|buch|chapter|section|episode|ep|chap|pt|sec|disque|disco|fichier|archivo|parte|teil|deel|capitulo|capítulo|partie)s?\z/i
  TRAILING_QUANTITY_OR_FILE_STRUCTURE = /(?:(?<![[:alnum:]:])\p{Nd}+[\s._\-\u2010-\u2015\u2212]*(?:cds?|discs?|disks?|files?|tracks?|chapters|disques?|discos?|fichiers?|archivos?)|\b(?:single|one|1|multi)[\s\-_]?file)\z/i
  LEADING_QUANTITY_MEDIA_UNIT_ONLY = /\A[\s._\-\u2010-\u2015\u2212]+(?:cds?|discs?|disks?|files?|tracks?|chapters|disques?|discos?|fichiers?|archivos?)\z/i
  BRACKETED_YEAR_METADATA_TAIL = /\A(?<inner>[^\[\]\(\)]+)(?<close>[\)\]])/
  BRACKETED_YEAR_LED_SEGMENT = /\A(?<open>[\(\[])\s*(?<digits>\p{Nd}{4})(?<tail>[^\r\n]*)\z/
  COMPACT_AUDIO_TECH_TOKEN = /\A\d+(?:kbps|khz|hz|bit)\z/
  AUDIOBOOK_CLOCK_DURATION_TAG = /[\(\[]\s*\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?\s*[\)\]]|(?<![[:alnum:]:])\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?(?![[:alnum:]:])/
  INNER_CLOCK_DURATION_TOKEN = /(?<![[:alnum:]:])\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?(?![[:alnum:]:])/
  EXACT_CLOCK_DURATION_TOKEN = /\A\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?\z/
  INNER_DECIMAL_QUANTITY_TOKEN = /(?<![[:alnum:]])(?:\p{Nd}{1,4}\.\p{Nd}{1,2}|(?:[1-9]\p{Nd}{1,3}|\p{Nd}),\p{Nd}{1,2})[\s._\-\u2010-\u2015\u2212]*(?:hours?|hrs?|mins?|minutes?|k?hz)(?![[:alnum:]])/i
  BRACKETED_RATIO_TAG = /
    (?:(?<pre_open>[\(\[])\s*(?<pre_unit>files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?)\s*(?<pre_close>[\)\]])[\s._\-\u2010-\u2015\u2212,:;\/\u2215\u2044\u2571\u29F8]*)?
    (?<open>[\(\[])\s*
    (?:(?<lead_unit>files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?)(?<lead_sep>[\s._\-\u2010-\u2015\u2212,:;#]+))?
    (?:(?<range_start>\p{Nd}+)(?:\s*[\-\u2010-\u2015\u2212~]\s*|\s+(?:to|through|thru|bis|hasta)\s+))?
    (?:
      (?<part>\p{Nd}{1,6})[\s._\-\u2010-\u2015\u2212]+(?:of|de|van|von|sur|di)(?<of_sep>[\s._\-\u2010-\u2015\u2212]+)(?<total>\p{Nd}{1,6})
      |
      (?<slash_part>\p{Nd}{1,3})\s*[\/\u2215\u2044\u2571\u29F8]\s*(?<slash_total>\p{Nd}{1,3})
    )
    (?:[\s._\-\u2010-\u2015\u2212]+(?<trail_unit>files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?))?
    \s*(?<close>[\)\]])
  /ix
  UNBRACKETED_MEDIA_RATIO_TAG = /
    (?<![[:alnum:]])
    (?<lead_unit>files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?)
    (?<lead_sep>[\s._\-\u2010-\u2015\u2212,:;#]+)
    (?:(?<range_start>\p{Nd}+)(?:\s*[\-\u2010-\u2015\u2212~]\s*|\s+(?:to|through|thru|bis|hasta)\s+))?
    (?:
      (?<part>\p{Nd}{1,6})[\s._\-\u2010-\u2015\u2212]+(?:of|de|van|von|sur|di)(?<of_sep>[\s._\-\u2010-\u2015\u2212]+)(?<total>\p{Nd}{1,6})
      |
      (?<slash_part>\p{Nd}{1,3})\s*[\/\u2215\u2044\u2571\u29F8]\s*(?<slash_total>\p{Nd}{1,3})
    )
    (?![[:alnum:]])
  /ix
  COMPLETE_RATIO_FOLLOWER = /\A(?:[\s._\-\u2010-\u2015\u2212]+(?:of|de|van|von|sur|di)[\s._\-\u2010-\u2015\u2212]+|\s*[\/\u2215\u2044\u2571\u29F8]\s*)(?<total>\p{Nd}{1,6})(?![\p{L}\p{N}])/i
  RATIO_ADJ_SEP_CHAR = /(?:->|=>|[\s._\-\u2010-\u2015\u2212,:;\)\]#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])/
  RATIO_CONTINUATION_NEXT_SEP = /(?:->|=>|[\s._\-\u2010-\u2015\u2212,:;#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])/
  RATIO_CODEC_RESET_SEP = /(?:->|=>|[,;#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])/
  PRECEDING_CODEC_RESET_SEP = /(?:->|=>|[,;\/\u2215\u2044\u2571\u29F8#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])/
  RATIO_CONTINUATION_FOLLOWER = /
    \A(?:
      (?:[\s._\-\u2010-\u2015\u2212]+(?:files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?))?
      (?<slash_prefix>[\s._\-\u2010-\u2015\u2212,:;\(\[\)\]]*)
      (?:
        [\/\u2215\u2044\u2571\u29F8](?<slash_sep>[\s._\-\u2010-\u2015\u2212,:;#\(\[\)\]\/\u2215\u2044\u2571\u29F8]*)(?<slash_num>\p{Nd}+)
        |
        [\s._\-\u2010-\u2015\u2212,:;\(\[\)\]\/\u2215\u2044\u2571\u29F8]*(?:of|de|van|von|sur|di)[\s._\-\u2010-\u2015\u2212,:;#\(\[\)\]]+(?<of_num>\p{Nd}+)
      )
      |
      (?<next_sep>#{RATIO_CONTINUATION_NEXT_SEP}*)(?<next_num>\p{Nd}+)
    )
  /ix
  FILE_OR_TRACK_UNIT_FOLLOWER = /\A[\s._\-\u2010-\u2015\u2212]+(?<unit>files?|tracks?|chapters|cds?|discs?|disks?|disques?|discos?|fichiers?|archivos?)(?![[:alnum:]])/i
  RATIO_ADJACENT_META_SEGMENT = /\A(?<adj_sep>#{RATIO_ADJ_SEP_CHAR}*)(?<bracket_meta>[\(\[][^\(\[\)\]]{1,80}[\)\]])/
  RATIO_ADJACENT_WORD_SEGMENT = /\A(?<adj_sep>#{RATIO_ADJ_SEP_CHAR}*)(?<word_meta>[\p{L}][\p{L}\p{N}\p{M}'’‘]*)(?![\p{L}\p{N}\p{M}])/
  RATIO_SLASH_BRACKET_SEGMENT = /
    \A
    (?:[\s._\-\u2010-\u2015\u2212]+(?:files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?))?
    (?<slash_prefix>[\s._\-\u2010-\u2015\u2212,:;\)\]]*)
    [\/\u2215\u2044\u2571\u29F8]
    [\s._\-\u2010-\u2015\u2212,:;\)\]\/\u2215\u2044\u2571\u29F8]*
    (?<bracket_meta>(?<open>[\(\[])[^\(\[\)\]]{1,80}(?<close>[\)\]]))
  /ix
  AUDIOBOOK_TRACK_COUNT_TAG = /(?<![[:alnum:]])(?<count>\p{Nd}{1,3})(?:\s+|[-_.\u2010-\u2015\u2212])(?<unit>tracks?)(?![[:alnum:]])/i
  TRACK_COUNT_ATTACHED_NUMBER_TAIL = /\A[\s._\-\u2010-\u2015\u2212,:;#\/\u2215\u2044\u2571\u29F8&+|~→×\u2715\u2716\u2A2F\u2795]+(?<num>\p{Nd}+)/
  TRACK_COUNT_ATTACHED_CLOCK_TAIL = /\A[\s._\-\u2010-\u2015\u2212,:;#\/\u2215\u2044\u2571\u29F8&+|~→×\u2715\u2716\u2A2F\u2795]+\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?(?![[:alnum:]:])/
  AUDIOBOOK_MEDIA_COUNT_TAG = /
    (?<![[:alnum:]:])
    (?<count>\p{Nd}+)[\s._\-\u2010-\u2015\u2212]*
    (?<unit>cds?|discs?|disks?|files?|tracks?|chapters|disques?|discos?|fichiers?|archivos?)
    (?![[:alnum:]])
  /ix
  INLINE_DATE_TOKEN = /
    (?<![[:alnum:]])
    (?:
      (?<y1>\p{Nd}{4})[\-.\/](?<m1>\p{Nd}{1,2})(?:[\-.\/](?<d1>\p{Nd}\p{Nd}?))?
      |
      (?<a2>\p{Nd}{1,2})[\-.\/](?<b2>\p{Nd}{1,2})[\-.\/](?<y2>\p{Nd}{4})
      |
      (?<m3>\p{Nd}{1,2})[\-.\/](?<y3>\p{Nd}{4})
    )
    (?![[:alnum:]])
  /x
  SINGULAR_DISC_UNIT_WORDS = %w[cd disc disk disque disco].to_set.freeze
  TRACK_COUNT_ATTACHED_WORD_TAIL = /\A[\s._\-\u2010-\u2015\u2212,:;#\/\u2215\u2044\u2571\u29F8&+|~→×\u2715\u2716\u2A2F\u2795]+(?<word>[\p{L}][\p{L}\p{N}]*)(?![\p{L}\p{N}])/
  TRACK_COUNT_ATTACHED_BRACKET_TAIL = /\A[\s._\-\u2010-\u2015\u2212,:;#\/\u2215\u2044\u2571\u29F8&+|~→×\u2715\u2716\u2A2F\u2795]+[\(\[]\s*(?:(?<num>\p{Nd}{1,4})|(?<roman>xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii|i))\s*[\)\]]/i
  TRACK_COUNT_ROMAN_TOKEN = /\A(?:xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii|i)\z/
  TRACK_COUNT_TAIL_CLOSER = /\A[\s._\-\u2010-\u2015\u2212,:;]*[\)\]]/
  SAME_BRACKET_REMAINDER = /\A[^\(\[\)\]]+[\)\]]/
  AUDIO_BITRATE_CONTEXT_WORDS = %w[m4b m4a mp3 flac aac ogg opus wma wav alac vbr abr].to_set.freeze
  AUDIOBOOK_BITRATE_CONTEXT_WORDS = (AUDIO_BITRATE_CONTEXT_WORDS + %w[cbr]).freeze
  EMPTY_BRACKET_SEGMENT = /\A[\(\[]\s*[\)\]]\z/
  USENET_YENC_PREFIX = /\byenc\s*\z/i
  READ_BY_AUTHOR_SEGMENT = /\A(?:the\s+)?author(?:\s+(?:unabridged|unabr\.?))?\z/
  ISO_DATE_TAIL_AFTER_YEAR = /\A[\-.\/](?<month>\p{Nd}{1,2})[\-.\/](?<day>\p{Nd}{1,2})(?![\p{L}\p{N}])/
  RATIO_SLASH_CLOCK_SEGMENT = /
    \A
    (?:[\s._\-\u2010-\u2015\u2212]+(?:files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?))?
    (?<slash_prefix>[\s._\-\u2010-\u2015\u2212,:;\(\[\)\]]*)
    [\/\u2215\u2044\u2571\u29F8]
    (?<slash_sep>[\s._\-\u2010-\u2015\u2212,:;\(\[\)\]\/\u2215\u2044\u2571\u29F8]*)
    (?<clock>\p{Nd}{1,3}:\p{Nd}\p{Nd}(?::\p{Nd}\p{Nd})?)(?![[:alnum:]:])
  /ix
  RATIO_SLASH_DATE_SEGMENT = /
    \A
    (?:[\s._\-\u2010-\u2015\u2212]+(?:files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?))?
    (?<slash_prefix>[\s._\-\u2010-\u2015\u2212,:;\(\[\)\]]*)
    [\/\u2215\u2044\u2571\u29F8]
    (?<slash_sep>[\s._\-\u2010-\u2015\u2212,:;\)\]\/\u2215\u2044\u2571\u29F8]*)
    (?<date_open>[\(\[])\s*
    (?:
      (?<y1>\p{Nd}{4})[\-.\/](?<m1>\p{Nd}{1,2})(?:[\-.\/](?<d1>\p{Nd}\p{Nd}?))?
      |
      (?<a2>\p{Nd}{1,2})[\-.\/](?<b2>\p{Nd}{1,2})[\-.\/](?<y2>\p{Nd}{4})
      |
      (?<m3>\p{Nd}{1,2})[\-.\/](?<y3>\p{Nd}{4})
    )
    \s*(?<date_close>[\)\]])
  /ix
  RATIO_SLASH_META_SEGMENT = /
    \A
    (?:[\s._\-\u2010-\u2015\u2212]+(?:files?|cds?|discs?|disks?|tracks?|disques?|discos?|fichiers?|archivos?))?
    [\s._\-\u2010-\u2015\u2212,:;\)\]]*
    [\/\u2215\u2044\u2571\u29F8]
    [\s._\-\u2010-\u2015\u2212,:;\)\]\/\u2215\u2044\u2571\u29F8]*
    (?:
      (?<bracket_meta>[\(\[][^\(\[\)\]]{1,40}[\)\]])
      |
      (?<word_meta>[\p{L}][\p{L}\p{N}\s._\-]{0,30}(?![\p{L}\p{N}]))
    )
  /ix
  NUMBERED_CHAPTER_NON_POSITION_FOLLOWERS = %w[
    cd cds disc discs disk disks file files track tracks
    disque disques disco discos fichier fichiers archivo archivos
    kbps khz hz bit bits hour hours hr hrs min mins minute minutes
  ].to_set.freeze
  SOURCE_QUALIFIER_WORDS = %w[audio audiobook mp3 retail unabridged unabr from].to_set.freeze
  SOURCE_MEDIUM_UNIT_WORDS = %w[cd cds disc discs disk disks].to_set.freeze
  TRAILING_SOURCE_QUALIFIER_WORD = /(?<![[:alnum:]])(?<word>[[:alpha:]][[:alnum:]]*)[\s._\-\u2010-\u2015]+\z/
  SPLIT_MEDIUM_UNIT_WORDS = %w[disc discs disk disks cd cds file files track tracks disque disques disco discos fichier fichiers archivo archivos].to_set.freeze
  QUANTITY_FIRST_MEDIA_LABEL = /
    (?<![[:alnum:]:])
    (?<count>\p{Nd}+)[\s._\-\u2010-\u2015\u2212]*
    (?<unit>cds?|discs?|disks?|files?|tracks?|chapters|disques?|discos?|fichiers?|archivos?)
    (?![[:alnum:]])
  /ix
  EXPLICIT_MEDIA_UNIT_FOLLOWER = /\A[\s._\-\u2010-\u2015\u2212]*(?:cds?|discs?|disks?|files?|tracks?|disques?|discos?|fichiers?|archivos?)(?![[:alnum:]])/i
  AUDIO_BITRATE_DURATION_FOLLOWER = /\A(?:(?:\.\p{Nd}\p{Nd}?)?[\s._\-\u2010-\u2015\u2212]*(?:k?hz|hours?|hrs?|mins?|minutes?)|[\s._\-\u2010-\u2015\u2212]*(?:kbps|kb\/s|bits?))(?![[:alnum:]])/i
  AUDIO_COMMA_DURATION_FOLLOWER = /\A,\p{Nd}\p{Nd}?[\s._\-\u2010-\u2015\u2212]*(?:k?hz|hours?|hrs?|mins?|minutes?)(?![[:alnum:]])/i
  SERIES_SEQUENCE_UNIT_WORDS = %w[part parts book books vol vols volume volumes tome tomes band bands buch parte partes partie parties teil teile deel delen].to_set.freeze
  SEQUENCE_TOKEN_PUNCTUATION = /[-.'’‘\u200D]+/
  BRACKETED_PUBLICATION_YEAR = /[\(\[]\s*(?<digits>\p{Nd}{4})\s*[\)\]]/
  BRACKETED_FOUR_DIGIT_NUMBER = /(?<open>[\(\[]\s*)(?<digits>\p{Nd}{4})(?<close>\s*[\)\]])/
  BRACKETED_ISBN_CANDIDATE = /[\(\[]\s*(?<digits>\p{Nd}{13}|\p{Nd}{9}(?:\p{Nd}|[Xx]))\s*[\)\]]/
  SPACED_BITRATE = /(?<![\p{L}\p{N}])(?<rate>\p{Nd}{2,4})\s+kbps(?![[:alnum:]])/i
  BITRATE_KBS_UNIT = /(?<![\p{L}\p{N}])(?<rate>\p{Nd}+)(?<sep>\s*)kb\/s(?![[:alnum:]])/i
  VBR_TOKEN = /(?<![[:alnum:]])vbr(?![[:alnum:]])/i
  PUBLICATION_YEAR_TOKEN = /\A(?:1[4-9]\d{2}|20\d{2})\z/
  BARE_AUDIO_BITRATES = %w[32 48 56 64 80 96 112 128 160 192 224 256 320].to_set.freeze
  BARE_AUDIO_BITRATE_SUFFIX = /(?<![\p{L}\p{N}])(?:32|48|56|64|80|96|112|128|160|192|224|256|320)[\s\)\]]*\z/
  AUDIO_EXTENSION_TOKEN = /\.(?<audio>m4b|m4a|mp3|flac|wav)(?![[:alnum:]])/i
  AUDIO_FORMAT_TOKEN = /(?<![[:alnum:]])(?<audio>m4b|m4a|mp3|flac|wav|alac)(?![[:alnum:]])/i
  AUDIO_FORMAT_FOLLOWER = /\A(?:[\s._\-\u2010-\u2015\u2212,:\/\u2215\u2044\u2571\u29F8]*|[\s._\-\u2010-\u2015\u2212\/\u2215\u2044\u2571\u29F8\)\]\(\[]*)(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|alac|vbr)(?![[:alnum:]])/i
  AUDIO_FORMAT_PRECEDER = /(?<![[:alnum:]])(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|alac|vbr)(?:[\s._\-\u2010-\u2015\u2212,:\/\u2215\u2044\u2571\u29F8]*|[\s._\-\u2010-\u2015\u2212\/\u2215\u2044\u2571\u29F8\)\]\(\[]*)\z/i
  AUDIOBOOK_FORMAT_FOLLOWER = /\A(?:[\s._\-\u2010-\u2015\u2212,:\/\u2215\u2044\u2571\u29F8]*|[\s._\-\u2010-\u2015\u2212\/\u2215\u2044\u2571\u29F8\)\]\(\[]*)(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|alac|vbr|cbr)(?![[:alnum:]])/i
  AUDIOBOOK_FORMAT_PRECEDER = /(?<![[:alnum:]])(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|alac|vbr|cbr)(?:[\s._\-\u2010-\u2015\u2212,:\/\u2215\u2044\u2571\u29F8]*|[\s._\-\u2010-\u2015\u2212\/\u2215\u2044\u2571\u29F8\)\]\(\[]*)\z/i
  FRACTIONAL_AUDIO_UNIT_FOLLOWER = /\A[\s._\-\u2010-\u2015\u2212]*(?:kbps|kb\/s|k?hz|bits?|hours?|hrs?|mins?|minutes?)(?![[:alnum:]])/i
  VBR_BITRATE_RANGE = /(?<![\p{L}\p{N}\-\u2212])(?<lower>\p{Nd}{2,4})\s*(?<sep>[~\-\u2010-\u2015\u2212])\s*(?<upper>\p{Nd}{2,4})\s*(?<unit>kbps|kb\/s)(?![[:alnum:]])/i
  BITRATE_RANGE_FOLLOWER = /\A\s*(?<sep>[~\-\u2010-\u2015\u2212])\s*(?<upper>\p{Nd}+)\s*(?:kbps|kb\/s)(?![[:alnum:]])/i
  LOSSLESS_AUDIO_CODEC = /(?<![[:alnum:]])(?:flac|wav)(?![[:alnum:]])/i
  ALAC_AUDIO_CODEC = /(?<![[:alnum:]])alac(?![[:alnum:]])/i
  BRACKETED_SOURCE_CODEC_OPEN = /[\(\[]\s*(?:(?:ripped|converted|encoded|transcoded|sourced)[\s._\-]+)?(?:from|via|source|src)(?![[:alnum:]])/i
  SOURCE_CODEC_BARE_WORD = /(?:flac|wav|alac|mp3|m4b|m4a|aac|ogg|opus|wma|aax|cd)/i
  SOURCE_CODEC_BARE_QUALIFIER = /(?:(?:vbr|cbr|abr|retail|lossless|lossy|stereo|mono|hq|lq|\p{Nd}+(?:[.,]\p{Nd}+)?[\s._\-]*(?:kbps|kb\/s|k?hz|bits?))[\s._\-]+)*/i
  SOURCE_CODEC_TARGET_WORD = /(?:mp3|m4a|m4b|aac|ogg|opus|wma|flac|wav|alac)/i
  SOURCE_CODEC_TARGET_WORD_EXACT = /\A#{SOURCE_CODEC_TARGET_WORD}\z/i
  SOURCE_CODEC_BARE_TOKEN = /(?<![[:alnum:]])#{SOURCE_CODEC_BARE_WORD}(?![[:alnum:]])/i
  SOURCE_CODEC_PAIRED_ITEM = /(?:\([^()]*?(?<![[:alnum:]])#{SOURCE_CODEC_BARE_WORD}(?![[:alnum:]])[^()]*\)|\[[^\[\]]*?(?<![[:alnum:]])#{SOURCE_CODEC_BARE_WORD}(?![[:alnum:]])[^\[\]]*\])/i
  SOURCE_CODEC_ITEM = /(?:#{SOURCE_CODEC_PAIRED_ITEM}|#{SOURCE_CODEC_BARE_WORD})/i
  SOURCE_CODEC_UNBRACKETED_LIST_SEP = /(?:[\s._\-]*[,;&+\/][\s._\-]*|[\s._\-]+(?:and|or)[\s._\-]+)/i
  SOURCE_CODEC_STEP_BARE_LIST = /#{SOURCE_CODEC_BARE_QUALIFIER}#{SOURCE_CODEC_BARE_WORD}(?:#{SOURCE_CODEC_UNBRACKETED_LIST_SEP}#{SOURCE_CODEC_BARE_QUALIFIER}#{SOURCE_CODEC_BARE_WORD})*/i
  SOURCE_CODEC_TARGET_ITEM = /(?:#{SOURCE_CODEC_PAIRED_ITEM}|#{SOURCE_CODEC_STEP_BARE_LIST}(?![[:alnum:]]))/i
  SOURCE_CODEC_ARROW_DELIMITER = /(?:->|=>|[#{Regexp.escape(CONTINUATION_ARROW_CHARS)}])/
  SOURCE_CODEC_CONVERSION_STEP = /(?:[\s:._\-\u2010-\u2015\u2212\/]+to[\s:._\-\u2010-\u2015\u2212\/]+#{SOURCE_CODEC_TARGET_ITEM}|[\s._]*#{SOURCE_CODEC_ARROW_DELIMITER}[\s._]*#{SOURCE_CODEC_TARGET_ITEM})/i
  SOURCE_CODEC_UNRESOLVED_STEP = /(?:[\s._]*#{SOURCE_CODEC_ARROW_DELIMITER}[\s._]*|[\s:._\-\u2010-\u2015\u2212\/]+to[\s:._\-\u2010-\u2015\u2212\/]+(?:\([^()]*\)|\[[^\[\]]*\]|(?![[:alpha:]])))/i
  SOURCE_CODEC_TRAILING_UNRESOLVED_STEP = /(?:#{SOURCE_CODEC_UNRESOLVED_STEP})?/i
  SOURCE_CODEC_STEP_DELIM_SUFFIX = /(?:[\s:._\-\u2010-\u2015\u2212\/]+to[\s:._\-\u2010-\u2015\u2212\/]+|[\s._]*#{SOURCE_CODEC_ARROW_DELIMITER}[\s._]*)\z/i
  SOURCE_CODEC_STEP_DELIM_PREFIX = /(?:[\s:._\-\u2010-\u2015\u2212\/]+to[\s:._\-\u2010-\u2015\u2212\/]+|[\s._]*#{SOURCE_CODEC_ARROW_DELIMITER}[\s._]*)/i
  SOURCE_CODEC_TERMINAL_STEP = /
    (?:
      [\s:._\-\u2010-\u2015\u2212\/]+to(?:[\s:._\-\u2010-\u2015\u2212\/]+|(?![[:alnum:]]))
    |
      [\s._]*#{SOURCE_CODEC_ARROW_DELIMITER}[\s._]*
    )
  /ix
  SOURCE_CODEC_PAIRED_PREFIX_QUALIFIER = /
    (?<![[:alnum:]])
    (?:
      (?:from|via|source|src)
      [\s:._\-\u2010-\u2015\u2212\/]+
      #{SOURCE_CODEC_PAIRED_ITEM}
    |
      (?:source|src)
      \s*:\s*
      #{SOURCE_CODEC_ITEM}
    )
    (?:
      #{SOURCE_CODEC_UNBRACKETED_LIST_SEP}
      #{SOURCE_CODEC_ITEM}
    |
      (?<![\)\]])[\s._\-]+
      #{SOURCE_CODEC_BARE_WORD}
    )*
    (?:#{SOURCE_CODEC_CONVERSION_STEP})*
    (?![[:alnum:]])
    #{SOURCE_CODEC_TRAILING_UNRESOLVED_STEP}
  /ix
  SOURCE_CODEC_QUALIFIER = /
    (?<![[:alnum:]])
    (?:
      (?:from|via|source|src)
      [\s:._\-\u2010-\u2015\u2212\/]+
      #{SOURCE_CODEC_ITEM}
      (?:
        #{SOURCE_CODEC_UNBRACKETED_LIST_SEP}
        #{SOURCE_CODEC_ITEM}
      |
        (?<![\)\]])[\s._\-]+
        #{SOURCE_CODEC_BARE_WORD}
      )*
      (?:#{SOURCE_CODEC_CONVERSION_STEP})*
      (?![[:alnum:]])
      #{SOURCE_CODEC_TRAILING_UNRESOLVED_STEP}
    |
      #{SOURCE_CODEC_ITEM}
      (?:
        #{SOURCE_CODEC_UNBRACKETED_LIST_SEP}
        #{SOURCE_CODEC_ITEM}
      |
        (?<![\)\]])[\s._\-]+
        #{SOURCE_CODEC_BARE_WORD}
      )*
      (?:
        [\s:._\-\u2010-\u2015\u2212\/]+(?:source|src|rip|master|transcode|input)(?![[:alnum:]])
      |
        (?:#{SOURCE_CODEC_CONVERSION_STEP})+(?![[:alnum:]])#{SOURCE_CODEC_TRAILING_UNRESOLVED_STEP}
      |
        #{SOURCE_CODEC_UNRESOLVED_STEP}
      )
    )
  /ix
  LOSSY_AUDIO_CODEC = /(?<![[:alnum:]])(?:mp3|m4b|m4a|aac|ogg|opus|wma)(?![[:alnum:]])/i
  NON_M4A_LOSSY_AUDIO_CODEC = /(?<![[:alnum:]])(?:mp3|m4b|aac|ogg|opus|wma)(?![[:alnum:]])/i
  DISCRETE_MEDIA_UNIT_FOLLOWER = /\A[\s._\-\u2010-\u2015\u2212]*(?:cds?|discs?|disks?|files?|tracks?|chapters|disques?|discos?|fichiers?|archivos?)(?![[:alnum:]])/i
  LEADING_CONTINUATION_SEPARATOR = /(?:->|=>|[#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])[\s._\-\u2010-\u2015\u2212,:;\/\u2215\u2044\u2571\u29F8\(\[]*\z/
  INTRA_TAG_LEADING_CONTINUATION = /(?:->|=>|[#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])[\s._\-\u2010-\u2015\u2212,:;]*\z/
  INTRA_TAG_TRAILING_CONTINUATION = /\A[\s._\-\u2010-\u2015\u2212,:;]*(?:->|=>|[#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])/
  INTRA_TAG_LEADING_PIPE = /\|[\s._\-\u2010-\u2015\u2212,:;]*\z/
  INTRA_TAG_TRAILING_PIPE = /\A[\s._\-\u2010-\u2015\u2212,:;]*\|/
  TRAILING_CONTINUATION_SEPARATOR = /\A[\s._\-\u2010-\u2015\u2212,:;\/\u2215\u2044\u2571\u29F8\)\]]*(?:->|=>|[#{Regexp.escape(CONTINUATION_SYMBOL_CHARS_NO_SLASH)}])/
  CROSS_BRACKET_LIST_SEPARATOR = /[\)\]][\s._\-\u2010-\u2015\u2212]*[,;][\s._\-\u2010-\u2015\u2212]*[\(\[]\s*\z/
  TRAILING_CROSS_BRACKET_LIST_SEPARATOR = /\A[\s._\-\u2010-\u2015\u2212]*[\)\]][\s._\-\u2010-\u2015\u2212]*[,;][\s._\-\u2010-\u2015\u2212]*[\(\[]/
  LEADING_FORBIDDEN_POSITION_SEPARATOR = /#{SERIES_GAP_FORBIDDEN_SEP}[\s._\-\u2010-\u2015\u2212,:;#\(\[]*\z/
  INTRA_BRACKET_TRAILING_FORBIDDEN_SEP = /\A[\s._\-\u2010-\u2015\u2212,]*#{SERIES_GAP_FORBIDDEN_SEP}[\s._\-\u2010-\u2015\u2212,:;]*[\)\]]/
  TITLE_CASE_NAME_SEGMENT = /\A(?:[[:upper:]][[:lower:]]+|(?:Ma?c|De|Di|Du|La|Le|Van|Von|Fitz)[[:upper:]][[:lower:]]+|[[:upper:]][[:lower:]]{0,2}['’‘][[:upper:]][[:lower:]]+|[[:upper:]][[:lower:]]*['’‘][[:lower:]]+)\z/
  SCENE_GROUP_NAME_SUFFIX = /-[A-Za-z][A-Za-z0-9]{1,30}\z/
  ROMAN_SEGMENT_VALUES = {
    "ii" => 2, "iii" => 3, "iv" => 4, "v" => 5, "vi" => 6, "vii" => 7,
    "viii" => 8, "ix" => 9, "x" => 10, "xi" => 11, "xii" => 12, "xiii" => 13,
    "xiv" => 14, "xv" => 15
  }.freeze
  SEQUENCE_MARKER_SIGNED_WORDS = (SequenceMarker::MARKER_WORDS + %w[t]).uniq.sort_by { |w| -w.length }.join("|").freeze
  AUTHOR_CREDIT_MARKER_WORDS = SequenceMarker::MARKER_WORDS.to_set.freeze
  AUTHOR_CREDIT_ROMAN_GLYPHS = {
    1000 => "m", 900 => "cm", 500 => "d", 400 => "cd",
    100 => "c", 90 => "xc", 50 => "l", 40 => "xl", 10 => "x", 9 => "ix", 5 => "v", 4 => "iv", 1 => "i"
  }.freeze
  AUTHOR_CREDIT_AMBIGUOUS_ROMAN = %w[di dix mi mix].to_set.freeze
  AUTHOR_CREDIT_ROMAN_VALUES = (1..3999).each_with_object({}) { |number, table|
    remaining = number
    roman = +""
    AUTHOR_CREDIT_ROMAN_GLYPHS.each do |value, glyph|
      while remaining >= value
        roman << glyph
        remaining -= value
      end
    end
    table[roman] = number.to_s unless AUTHOR_CREDIT_AMBIGUOUS_ROMAN.include?(roman)
  }.freeze
  AUTHOR_CREDIT_FOLLOWER_WORDS = (
    SequenceMarker::MARKER_WORDS +
    ReleaseParserService.language_tokens +
    %w[epub pdf mobi azw azw3 fb2 ebook audiobook cbr cbz retail multi m4a m4b mp3 flac]
  ).to_set.freeze
  AUTHOR_CREDIT_GLUED_VOLUME = /\A(?:#{SEQUENCE_MARKER_SIGNED_WORDS})(0*\d+)\z/
  STORED_POSITION_MARKER_WORDS = (SequenceMarker::MARKER_WORDS + %w[t no number num]).uniq.sort_by { |w| -w.length }.join("|").freeze
  STORED_POSITION_PREFIX = /(?:(?:#{STORED_POSITION_MARKER_WORDS})(?:[\s._\-]*#[\s._]*|\.?[\s_]+|\.(?=[+\u2212\d]))|#\s*)/i
  STORED_POSITION_ROMAN_PREFIX = /(?:(?:#{STORED_POSITION_MARKER_WORDS})[\s._#]+|#\s*)/i
  SIGNED_SEQUENCE_MARKER = /(?<![\p{L}\p{N}'`´’‘])(?:#{SEQUENCE_MARKER_SIGNED_WORDS})(?:(?:[\s._\-]*#[\s._]*|[\s._\-]*[\s_])-|[\s._#\-]*\u2212)(?=\p{Nd})/i
  RECORDED_POSITION_DECIMAL = /\A#{STORED_POSITION_PREFIX}?(?<sign>[+\-\u2212])?(?:(?<whole>\d+)(?:[.,](?<frac>\d+))?|[.,](?<lead_frac>\d+))\z/i
  RECORDED_POSITION_ROMAN_CANDIDATE = /\A#{STORED_POSITION_ROMAN_PREFIX}?(?<roman>[ivxlcdm]+)\z/i
  NEGATIVE_NUMBER_SIGN_PREFIX = /(?:[\s#\(\[:;,]-|(?<!\p{Nd})\u2212)\z/
  ZERO_PADDED_COMMA_LIST = /(?<![\p{L}\p{N}])(\p{Nd}{2,}),(?=\p{Nd})/
  UNPARSEABLE_SERIES_POSITION = :unparseable
  SEGMENT_NUMBER_PATTERN = /
    (?<![\p{L}\p{N}])
    (?:(?<seq>volume)\s+(?<seq_neg>\u2212)?)?
    (?:
      (?<whole>\p{Nd}+)(?:\.(?<frac>\p{Nd}+)|,(?<cfrac>\p{Nd}\p{Nd}?))?
      |
      (?<roman>xv|xiv|xiii|xii|xi|ix|x|viii|vii|vi|iv|v|iii|ii)
    )
    (?![\p{L}\p{N}])
  /ix
  SIGNED_NEGATIVE_NUMBER = /(?:(?:\A|[\s#\(\[:;,])-|\u2212)[.,]?\p{Nd}/
  YEAR_TAIL_BARE_BITRATE_WITH_CODEC = /
    (?<![\p{L}\p{N}])
    (?:
      (?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|vbr)[\s._\-\u2010-\u2015,:\/\u2215\u2044\u2571\u29F8]+(?:32|48|56|64|80|96|112|128|160|192|224|256|320)
      |
      (?:32|48|56|64|80|96|112|128|160|192|224|256|320)[\s._\-\u2010-\u2015,:\/\u2215\u2044\u2571\u29F8]+(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|vbr)
    )
    (?![\p{L}\p{N}])
  /ix
  AUDIOBOOK_BARE_BITRATE_WITH_CODEC = /
    (?<![\p{L}\p{N}])
    (?:
      (?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|vbr|cbr)[\s._\-\u2010-\u2015,:\/\u2215\u2044\u2571\u29F8]+(?:32|48|56|64|80|96|112|128|160|192|224|256|320)
      |
      (?:32|48|56|64|80|96|112|128|160|192|224|256|320)[\s._\-\u2010-\u2015,:\/\u2215\u2044\u2571\u29F8]+(?:m4b|m4a|mp3|flac|aac|ogg|opus|wma|wav|vbr|cbr)
    )
    (?![\p{L}\p{N}])
  /ix
  SINGLE_FILE_STRUCTURE_TAG = /\b(?:single|one|1)[\s\-_]?file\b/i
  MULTI_FILE_STRUCTURE_TAG = /\bmulti[\s\-_]?file\b/i
  NARRATOR_CONJUNCTION = /[\s._-]+(?:(?i:and|plus|with|featuring|feat\.?|ft\.?|alongside|including|und|et|en|og|och|oraz|mit|avec|con|com|met|med))[\s._-]+|\s+(?-i:y|e)\s+/
  ILLUSTRATOR_CONJUNCTION = /[,;]\s*(?:(?:(?i:and|und|et|en|og|och|oraz|&)|(?-i:y|e))\s+)?|\s+(?:(?i:and|und|et|en|og|och|oraz|&)|(?-i:y|e))\s+/
  LEADING_SERIES_ARTICLE = /\A(?:the|a|an)\s+/i
  BRACKET_DELIMITER_PATTERN = /[\(\[\)\]\uFF08\uFF09\uFF3B\uFF3D]/
  BRACKET_SKELETON_SEGMENT = /[\(\[\)\]]|[^\(\[\)\]]+/
  SEQUEL_AUDIO_FORMAT_WORDS = %w[m4a m4b mp3 flac].to_set.freeze
  SEQUEL_FORMAT_WORDS = (%w[epub pdf mobi azw azw3 fb2 ebook audiobook cbr cbz retail multi] + SEQUEL_AUDIO_FORMAT_WORDS.to_a).to_set.freeze
  SEQUEL_LANGUAGE_TAG_WORDS = (ReleaseParserService.language_tokens - SEQUEL_FORMAT_WORDS.to_a).to_set.freeze
  SEQUEL_RELEASE_TAG_WORDS = (SEQUEL_LANGUAGE_TAG_WORDS | SEQUEL_FORMAT_WORDS).freeze
  SEQUEL_RELEASE_METADATA = /[\(\[]\s*\d{4}\s*[\)\]]|(?<![\p{L}\p{N}])\d{2,3}\s+kbps\b/i
  SEQUEL_PUBLICATION_YEAR = /\A(?:1[89]\d{2}|20\d{2})\z/
  AUDIO_FILE_EXTENSIONS = %w[m4b m4a mp3 flac aac ogg opus wma wav aax alac].to_set.freeze
  SOURCE_CODEC_TRIGGER = /(?<![[:alnum:]])(?:from|via|source|src|rip|master|transcode|input|to)(?![[:alnum:]])|#{SOURCE_CODEC_ARROW_DELIMITER}/i
  BITRATE_SEQUENCE_PRECEDER = /(?:[#№]|(?<![[:alnum:]])(?:book|bk|vol|volume|part|pt|no|nr|num|number|tome|partie|livre|band|teil|buch|tomo|parte|libro|livro|volumen|deel|boek|том|часть|книга|выпуск|t))[\s._\-\u2010-\u2015\u2212#]*\z/i
  private_constant :LEGACY_RELEASE_NOISE_WORDS, :LEGACY_RELEASE_NOISE_WORDS_SET, :RELEASE_NOISE_WORDS, :RELEASE_NOISE_WORDS_SET, :EXPLICIT_NARRATOR_NOISE_WORDS, :RELEASE_STOPWORDS,
    :TRAILING_SCENE_TRAILER, :UNWRAPPED_SCENE_TRAILER, :WRAPPED_PREFIX_SCENE_TRAILER, :SCENE_GROUP_RUN_PATTERN, :SCENE_GROUP_RUN_SEGMENT, :SCENE_GROUP_FORMAT_TOKENS,
    :SCENE_GROUP_CHAIN_QUALIFIERS, :SCENE_GROUP_TECH_TOKEN, :SCENE_GROUP_NAME_PATTERN,
    :TRAILING_SCENE_GROUP, :SINGLE_TRAILING_BOOK_EXTENSION,
    :BRACKETED_ARCHIVE_TAG, :TRAILING_ZIP_EXTENSION, :NARRATOR_NAME_WORD,
    :LEGACY_BRACKETED_NARRATOR_CREDIT, :BRACKETED_NARRATOR_CREDIT, :NON_NARRATOR_CREDIT_WORDS,
    :SERIES_LEADING_CONTINUATION_WORDS,
    :CONTINUATION_ARROW_CHARS, :CONTINUATION_SYMBOL_CHARS_NO_SLASH, :CONTINUATION_SYMBOLS, :CONTINUATION_SYMBOLS_PATTERN, :CONTINUATION_SYMBOL_TOKENS, :SERIES_GAP_TOKEN_PATTERN,
    :COLLECTION_HEAD_WORDS, :COLLECTION_TAIL_WORDS, :COLLECTION_DISQUALIFYING_PHRASES, :DISQUALIFYING_PHRASES, :COMPACT_TECHNICAL_QUALIFIERS, :COMPOUND_DERIVATIVE_PREFIXES, :COMPACT_TECHNICAL_SUFFIXES, :COMPOUND_DERIVATIVE_SUFFIXES, :UNAMBIGUOUS_COMPOUND_DERIVATIVE_SUFFIXES, :UNAMBIGUOUS_COMPOUND_DERIVATIVE_PREFIXES, :CYRILLIC_DISQUALIFYING_STEMS,
    :FULL_CAST_PHRASES, :FULL_CAST_COMPACT_WORDS, :EMPTY_SET,
    :COMPACT_DISQUALIFYING_PHRASES, :ADAPTATION_DISQUALIFYING_WORDS, :UNLABELED_SUPPLEMENT_DISQUALIFYING_WORDS, :LOCALIZED_PARTIAL_CONTENT_WORDS, :EXPLICIT_NARRATOR_DISQUALIFYING_WORDS,
    :SERIES_DISQUALIFYING_WORDS,
    :SCENE_GROUP_DISQUALIFYING_WORDS,
    :NON_COMIC_DISQUALIFYING_WORDS,
    :NON_BARE_NARRATOR_WORDS, :NAME_PARTICLES, :BRACKETED_HEX_HASH, :EXACT_BRACKETED_HEX_HASH, :STANDARD_CHECKSUM_LENGTHS,
    :WRAPPER_BOUNDARY_SEPARATORS, :WRAPPER_TRAILER_SEPARATORS, :UNBRACKETED_TRAILER_WORD_TAIL, :UNBRACKETED_TRAILER_META_TAIL,
    :UNBRACKETED_AUDIO_STRUCTURE_TAIL, :UNBRACKETED_CODEC_BITRATE_TAIL, :UNBRACKETED_TRAILER_WORDS,
    :UNBRACKETED_CASE_SENSITIVE_TRAILER_WORDS,
    :SINGLE_TRAILING_USENET_SUFFIX, :ORDINAL_EDITION_NOTE, :BRACKETED_EDITION_NOTE,
    :BRACKETED_ILLUSTRATOR_CREDIT, :BRACKETED_INLINE_ILLUSTRATOR_CREDIT, :ILLUSTRATOR_NAME_TOKEN,
    :ILLUSTRATOR_BOUNDARY_CI_WORDS, :ILLUSTRATOR_BOUNDARY_CS_WORDS,
    :ILLUSTRATOR_BOUNDARY, :UNBRACKETED_ILLUSTRATOR_CREDIT, :SOURCE_SPAN_APOSTROPHES, :APOSTROPHE_CHAR_PATTERN,
    :AUTHOR_CREDIT_APOSTROPHE_CHARS, :AUTHOR_CREDIT_LETTER_OR_DIGIT,
    :AUTHOR_CREDIT_MARKER_WORDS, :AUTHOR_CREDIT_ROMAN_GLYPHS, :AUTHOR_CREDIT_AMBIGUOUS_ROMAN,
    :AUTHOR_CREDIT_ROMAN_VALUES, :AUTHOR_CREDIT_FOLLOWER_WORDS, :AUTHOR_CREDIT_GLUED_VOLUME,
    :SOURCE_SPAN_JOINERS, :SOURCE_SPAN_TOKEN,
    :SOURCE_SPAN_STRIPPED_TOKEN, :SOURCE_SPAN_SPLIT_TOKEN, :SERIES_TAG_WORD,
    :BRACKETED_SERIES_TAG, :BARE_BRACKETED_NARRATOR_TAG,
    :ABRIDGED_MARKER, :UNABRIDGED_SPLIT_PREFIX, :SERIES_POSITION_SEPARATOR, :SERIES_GAP_INTER_SEPARATOR, :SERIES_GAP_BRACKET_SEGMENT, :SERIES_GAP_FORBIDDEN_SEP, :SERIES_GAP_METADATA_WORD, :RECORDED_SERIES_POSITION_SYMBOL_CONT, :RECORDED_SERIES_POSITION_WORD_CONT, :RECORDED_SERIES_RANGE_CONNECTORS, :INLINE_SERIES_NUMBER_SEPARATOR,
    :COMPACT_SEQUENCE_PREFIXES, :LOCALIZED_SEQUENCE_PLURALS, :SEQUENCE_MARKER_WORDS_SET, :CARDINAL_ONES, :CARDINAL_TEENS, :CARDINAL_TENS, :ENGLISH_CARDINAL_WORDS, :ENGLISH_CARDINAL_ALTERNATION,
    :COMPACT_REVISION_SUFFIX, :COMPACT_REVISION_PREFIX, :COMPACT_BITRATE_UNIT, :COMPACT_HZ_UNIT,
    :COMPACT_DECIMAL_KHZ_3, :COMPACT_DECIMAL_KHZ_2, :COMPACT_BITRATE_PREFIX, :COMPACT_DIGITS_SUFFIX, :COMPACT_LIST_CONNECTORS,
    :COMPACT_ABBREV_LETTERED_UNIT, :COMPACT_ABBREV_SE_HEAD, :COMPACT_ABBREV_SE_PART, :COMPACT_ABBREV_SEQ_HEAD, :COMPACT_ABBREV_SEQ_STEP, :COMPACT_SINGLE_LARGE_ROMAN, :USENET_SUBJECT_FILE_INDEX, :USENET_CLOSING_QUOTES, :USENET_YENC_SUFFIX,
    :SPLIT_POSITION_RATIO, :BRACKETED_DATE_SPAN, :BRACKETED_HYPHENATED_ISBN, :BRACKETED_ANY_ISBN, :BRACKETED_VIP_TAG, :BRACKETED_EBOOK_LIT_SEGMENT, :EBOOK_FORMAT_COMPANION_TOKENS, :EBOOK_FORMAT_LIST_TOKENS, :BRACKETED_EBOOK_SECTION_SPLIT, :BRACKETED_EBOOK_WORD_TOKEN, :EBOOK_LIT_TOKEN, :VIP_QUALIFIED_NOUN_AFTER, :STANDALONE_LIT_SECTION, :QUANTITY_BRACKETED_BETWEEN, :QUANTITY_RANGE_BETWEEN, :QUANTITY_RANGE_SEPARATOR_ONLY, :SERIES_STANDALONE_BRACKET_OPEN, :BRACKETED_NUMBER_OPEN, :NUMBER_RANGE_OR_LIST_BEFORE_TAG, :STANDALONE_DURATION_OR_BITRATE, :SPLIT_MEDIA_UNIT_LABEL, :TRAILING_BRACKET_YEAR_SEPARATORS, :SPLIT_UNIT_WORD_AT_END, :TRAILING_QUANTITY_OR_FILE_STRUCTURE, :LEADING_QUANTITY_MEDIA_UNIT_ONLY, :BRACKETED_YEAR_METADATA_TAIL, :BRACKETED_YEAR_LED_SEGMENT, :COMPACT_AUDIO_TECH_TOKEN, :AUDIOBOOK_CLOCK_DURATION_TAG, :INNER_CLOCK_DURATION_TOKEN, :EXACT_CLOCK_DURATION_TOKEN, :INNER_DECIMAL_QUANTITY_TOKEN, :BRACKETED_RATIO_TAG, :UNBRACKETED_MEDIA_RATIO_TAG, :COMPLETE_RATIO_FOLLOWER, :RATIO_ADJ_SEP_CHAR, :RATIO_CONTINUATION_NEXT_SEP, :RATIO_CODEC_RESET_SEP, :PRECEDING_CODEC_RESET_SEP, :RATIO_CONTINUATION_FOLLOWER, :FILE_OR_TRACK_UNIT_FOLLOWER, :RATIO_ADJACENT_META_SEGMENT, :RATIO_ADJACENT_WORD_SEGMENT, :RATIO_SLASH_BRACKET_SEGMENT, :AUDIOBOOK_TRACK_COUNT_TAG, :AUDIOBOOK_MEDIA_COUNT_TAG, :INLINE_DATE_TOKEN, :SINGULAR_DISC_UNIT_WORDS, :TRACK_COUNT_ATTACHED_NUMBER_TAIL, :TRACK_COUNT_ATTACHED_CLOCK_TAIL, :TRACK_COUNT_ATTACHED_WORD_TAIL, :TRACK_COUNT_ATTACHED_BRACKET_TAIL, :TRACK_COUNT_ROMAN_TOKEN, :TRACK_COUNT_TAIL_CLOSER, :SAME_BRACKET_REMAINDER, :AUDIO_BITRATE_CONTEXT_WORDS, :AUDIOBOOK_BITRATE_CONTEXT_WORDS, :EMPTY_BRACKET_SEGMENT, :USENET_YENC_PREFIX, :READ_BY_AUTHOR_SEGMENT, :ISO_DATE_TAIL_AFTER_YEAR, :RATIO_SLASH_CLOCK_SEGMENT, :RATIO_SLASH_DATE_SEGMENT, :RATIO_SLASH_META_SEGMENT, :NUMBERED_CHAPTER_NON_POSITION_FOLLOWERS, :SPLIT_MEDIUM_UNIT_WORDS, :QUANTITY_FIRST_MEDIA_LABEL, :EXPLICIT_MEDIA_UNIT_FOLLOWER,
    :AUDIO_BITRATE_DURATION_FOLLOWER, :AUDIO_COMMA_DURATION_FOLLOWER,
    :SERIES_SEQUENCE_UNIT_WORDS, :SEQUENCE_TOKEN_PUNCTUATION,
    :BRACKETED_PUBLICATION_YEAR, :BRACKETED_FOUR_DIGIT_NUMBER,
    :BRACKETED_ISBN_CANDIDATE,
    :SPACED_BITRATE, :BITRATE_KBS_UNIT, :VBR_TOKEN,
    :PUBLICATION_YEAR_TOKEN, :BARE_AUDIO_BITRATES, :BARE_AUDIO_BITRATE_SUFFIX, :AUDIO_EXTENSION_TOKEN,
    :AUDIO_FORMAT_TOKEN, :AUDIO_FORMAT_FOLLOWER, :AUDIO_FORMAT_PRECEDER, :FRACTIONAL_AUDIO_UNIT_FOLLOWER, :VBR_BITRATE_RANGE, :BITRATE_RANGE_FOLLOWER, :LOSSLESS_AUDIO_CODEC, :ALAC_AUDIO_CODEC, :BRACKETED_SOURCE_CODEC_OPEN, :SOURCE_CODEC_BARE_WORD, :SOURCE_CODEC_BARE_QUALIFIER, :SOURCE_CODEC_TARGET_WORD, :SOURCE_CODEC_TARGET_WORD_EXACT, :SOURCE_CODEC_BARE_TOKEN, :SOURCE_CODEC_PAIRED_ITEM, :SOURCE_CODEC_ITEM, :SOURCE_CODEC_UNBRACKETED_LIST_SEP, :SOURCE_CODEC_STEP_BARE_LIST, :SOURCE_CODEC_TARGET_ITEM, :SOURCE_CODEC_ARROW_DELIMITER, :SOURCE_CODEC_CONVERSION_STEP, :SOURCE_CODEC_UNRESOLVED_STEP, :SOURCE_CODEC_TRAILING_UNRESOLVED_STEP, :SOURCE_CODEC_STEP_DELIM_SUFFIX, :SOURCE_CODEC_STEP_DELIM_PREFIX, :SOURCE_CODEC_TERMINAL_STEP, :SOURCE_CODEC_PAIRED_PREFIX_QUALIFIER, :SOURCE_CODEC_QUALIFIER, :LOSSY_AUDIO_CODEC, :NON_M4A_LOSSY_AUDIO_CODEC, :DISCRETE_MEDIA_UNIT_FOLLOWER,
    :SCENE_GROUP_NAME_SUFFIX, :ROMAN_SEGMENT_VALUES, :SEQUENCE_MARKER_SIGNED_WORDS, :STORED_POSITION_MARKER_WORDS, :STORED_POSITION_PREFIX, :STORED_POSITION_ROMAN_PREFIX, :SIGNED_SEQUENCE_MARKER, :RECORDED_POSITION_DECIMAL, :RECORDED_POSITION_ROMAN_CANDIDATE, :NEGATIVE_NUMBER_SIGN_PREFIX, :ZERO_PADDED_COMMA_LIST, :UNPARSEABLE_SERIES_POSITION, :SEGMENT_NUMBER_PATTERN,
    :SINGLE_FILE_STRUCTURE_TAG, :MULTI_FILE_STRUCTURE_TAG, :NARRATOR_CONJUNCTION, :ILLUSTRATOR_CONJUNCTION, :LEADING_SERIES_ARTICLE,
    :SIGNED_NEGATIVE_NUMBER, :YEAR_TAIL_BARE_BITRATE_WITH_CODEC, :AUDIOBOOK_BARE_BITRATE_WITH_CODEC, :AUDIOBOOK_FORMAT_FOLLOWER,
    :AUDIOBOOK_FORMAT_PRECEDER, :SOURCE_QUALIFIER_WORDS, :SOURCE_MEDIUM_UNIT_WORDS, :TRAILING_SOURCE_QUALIFIER_WORD,
    :LEADING_CONTINUATION_SEPARATOR, :INTRA_TAG_LEADING_CONTINUATION, :INTRA_TAG_TRAILING_CONTINUATION, :INTRA_TAG_LEADING_PIPE, :INTRA_TAG_TRAILING_PIPE, :TRAILING_CONTINUATION_SEPARATOR, :CROSS_BRACKET_LIST_SEPARATOR, :TRAILING_CROSS_BRACKET_LIST_SEPARATOR, :LEADING_FORBIDDEN_POSITION_SEPARATOR, :INTRA_BRACKET_TRAILING_FORBIDDEN_SEP, :TITLE_CASE_NAME_SEGMENT,
    :BRACKET_DELIMITER_PATTERN, :BRACKET_SKELETON_SEGMENT,
    :SEQUEL_AUDIO_FORMAT_WORDS, :SEQUEL_FORMAT_WORDS, :SEQUEL_LANGUAGE_TAG_WORDS, :SEQUEL_RELEASE_TAG_WORDS, :SEQUEL_RELEASE_METADATA,
    :SEQUEL_PUBLICATION_YEAR, :AUDIO_FILE_EXTENSIONS, :SOURCE_CODEC_TRIGGER, :BITRATE_SEQUENCE_PRECEDER

  Result = Data.define(:total, :breakdown, :detected_languages, :detected_format, :total_before_file_size) do
    def initialize(total:, breakdown:, detected_languages:, detected_format:, total_before_file_size: total)
      super(
        total: total,
        breakdown: breakdown,
        detected_languages: detected_languages,
        detected_format: detected_format,
        total_before_file_size: total_before_file_size
      )
    end

    def high_confidence?
      total >= 90
    end

    def medium_confidence?
      total >= 70 && total < 90
    end

    def low_confidence?
      total < 70
    end
  end

  def initialize(search_result, request)
    @search_result = search_result
    @request = request
    @book = request.book
    @parsed = ReleaseParserService.parse(search_result.title)
    @format_preferences = FormatPreferenceService.evaluate(title: search_result.title, book_type: @book.book_type, parsed: @parsed)
    @comic_issue_match = classify_comic_issue_match
  end

  def score
    issue_status = @comic_issue_match&.fetch(:status, nil)
    format_score = calculate_format_score
    size_limit = file_size_limit
    auto_select_allowed = @format_preferences.auto_select_allowed &&
      !explicit_format_conflict? &&
      !ambiguous_title_alias_match? &&
      !sequel_title_conflict? &&
      !extra_title_words? &&
      (@comic_issue_match.nil? || issue_status == :exact) &&
      size_limit[:allowed]
    breakdown = {
      title: calculate_title_score,
      author: calculate_author_score,
      language: calculate_language_score,
      format: format_score,
      health: calculate_health_score,
      preference_adjustment: @format_preferences.score_adjustment,
      file_size_adjustment: size_limit[:adjustment],
      file_size_status: size_limit[:status],
      auto_select_allowed: auto_select_allowed,
      scorer_version: SCORE_VERSION,
      extension: @format_preferences.matched_extension,
      extensions: @format_preferences.detected_extensions,
      audiobook_structure: @format_preferences.audiobook_structure,
      audio_bitrate_kbps: @format_preferences.audio_bitrate_kbps
    }
    if @comic_issue_match
      breakdown.merge!(
        issue_match: @comic_issue_match[:status],
        requested_issue_number: @comic_issue_match[:requested],
        detected_issue_number: @comic_issue_match[:detected],
        issue_adjustment: comic_issue_adjustment
      )
    end

    base_total = WEIGHTS.sum do |key, weight|
      (breakdown[key] * weight) / 100.0
    end.round

    match_total = base_total + @format_preferences.score_adjustment + comic_issue_adjustment
    # Size comes off the capped score so a bonus above 100 cannot absorb the penalty.
    total_before_file_size = bounded_release_total(match_total, issue_status)
    total = bounded_release_total(total_before_file_size + size_limit[:adjustment], issue_status)

    Result.new(
      total: total,
      breakdown: breakdown,
      detected_languages: @parsed[:languages],
      detected_format: @parsed[:format],
      total_before_file_size: total_before_file_size
    )
  end

  class << self
    def score(search_result, request)
      new(search_result, request).score
    end

    def extra_title_words?(search_result, request)
      new(search_result, request).send(:extra_title_words?)
    end

    def file_size_assessment(size_bytes, book_type)
      limits = SettingsService.file_size_limits_for(book_type)
      min_bytes = limits[:min_bytes]
      max_bytes = limits[:max_bytes]
      return { adjustment: 0, status: nil, allowed: true } if min_bytes.nil? && max_bytes.nil?

      # Newznab and Jackett report enclosure length 0 when the size is unknown.
      return { adjustment: 0, status: "unknown", allowed: true } if size_bytes.nil? || size_bytes.to_i <= 0

      size = size_bytes.to_i
      if min_bytes && size < min_bytes
        out_of_range_file_size("below_min")
      elsif max_bytes && size > max_bytes
        out_of_range_file_size("above_max")
      else
        { adjustment: 0, status: "within", allowed: true }
      end
    end

    private

    def out_of_range_file_size(status)
      {
        adjustment: FILE_SIZE_OUT_OF_RANGE_PENALTY,
        status: status,
        allowed: false
      }
    end
  end

  private

  def calculate_title_score
    return 100 if @comic_issue_match&.fetch(:status, nil) == :exact

    # Every marker is rewritten to "volume N", so trigrams cannot tell
    # volume 2 from volume 3. A mismatched number is a different book.
    comparable = comparable_titles
    return 0 if comparable.empty?
    return 0 if sequel_title_conflict?

    release_key = release_title_key
    book_titles = comparable
      .map { |title| TitleKey.new(SequenceMarker.neutralize(title)).canonical }
      .reject(&:blank?)

    return 0 if release_key.canonical.blank? || book_titles.empty?

    # Localized/original title aliases are equivalent only as complete phrases.
    # Very short inferred titles are too collision-prone unless they lead the
    # release name (for example, "It" must not match "The Institute").
    if comparable.any? { |title| exact_normalized_title_match?(title) }
      100
    else
      book_titles.map { |title| trigram_similarity(release_key.canonical, title) }.max
    end
  end

  def exact_title_phrase_match?(release_form, book_tokens, short_title:, respect_apostrophe_boundaries: true)
    matches = release_form.phrase_matches(book_tokens, short_title: short_title, respect_boundaries: respect_apostrophe_boundaries)
    return false if matches.empty?

    tokens = release_form.tokens
    skip_bitrate, skip_lang, skip_release_tag = sequel_skip_tables(tokens)
    phrase_explicit_vol = book_tokens.each_cons(2).any? { |w, num| w == SequenceMarker::NEUTRAL_MARKER && num.match?(/\A\d+\z/) }
    after_phrase_stub = phrase_explicit_vol ? [ SequenceMarker::NEUTRAL_MARKER, "1" ] : []
    token_cache = {}
    matches.any? do |end_index|
      !linear_leading_sequel_at?(tokens, end_index, nil, skip_bitrate, skip_lang, skip_release_tag, after_phrase_stub, token_cache)
    end
  end

  def exact_normalized_title_match?(book_title, respect_apostrophe_boundaries: true)
    return false if SequenceMarker.conflict?(book_title, prepared_release_title)

    book_key = TitleKey.new(SequenceMarker.neutralize(book_title))
    release_key = release_title_key
    book_key.forms.any? do |title|
      book_tokens = title.split
      release_key.phrase_forms.any? do |release_form|
        exact_title_phrase_match?(
          release_form,
          book_tokens,
          short_title: book_key.short?,
          respect_apostrophe_boundaries: respect_apostrophe_boundaries
        )
      end
    end
  end

  # The author credit is not part of the title, so initials cannot finish a
  # marker ("The Red Book C. G. Jung").
  def prepared_release_title
    @prepared_release_title ||= without_audiobook_file_count(
      strip_sequel_release_metadata(
        mask_validated_audiobook_bitrate_ranges(
          strip_author_credit(
            @search_result.title.to_s,
            author: @book.author,
            protected_title: @book.title
          )
        ),
        preserve_title: @book.title
      )
    )
  end

  def audiobook_bitrate_range_allowed?
    return false unless @book.audiobook?

    exts = Array(@parsed[:extensions])
    return true if exts.empty?

    exts.any? { |ext| AUDIO_FILE_EXTENSIONS.include?(ext) }
  end

  def mask_validated_audiobook_bitrate_ranges(source)
    return source unless audiobook_bitrate_range_allowed? && VBR_BITRATE_RANGE.match?(source)

    protected_spans = merge_spans(phrase_spans_for_phrases(source, book_title_variant_span_phrases))
    spans = validated_bitrate_range_spans(source, protected_spans)
    spans.empty? ? source : mask_spans_preserving_bytes(source, spans)
  end

  def without_audiobook_file_count(title)
    return title unless @parsed[:format] == :audiobook

    text = title.to_s
    return text unless ReleaseParserService::ONE_FILE_COUNT_PATTERN.match?(text)

    spans = if @book.title.present?
      tokens = normalize_author_credit_marker_tokens(author_credit_byte_tokens(text))
      merge_already_sorted_spans(
        match_sorted_phrase_byte_spans(tokens, author_credit_phrase_forms(@book.title))
      )
    else
      []
    end
    gsub_outside_spans_with_spans(text, ReleaseParserService::ONE_FILE_COUNT_PATTERN, spans) { " " }
  end

  def comparable_titles
    @comparable_titles ||= SearchTitleVariantService.call(@book.title).reject { |title|
      SequenceMarker.conflict?(title, prepared_release_title)
    }
  end

  def sequel_title_conflict?
    return false if @comic_issue_match
    return @sequel_title_conflict if instance_variable_defined?(:@sequel_title_conflict)

    conflicting, compatible = comparable_titles.partition { |title| linear_sequel_conflict?(title, prepared_release_title) }
    @sequel_title_conflict = comparable_titles.empty? ||
      (conflicting.any? && compatible.none? { |title| exact_normalized_title_match?(title) })
  end

  def release_title_key
    @release_title_key ||= TitleKey.new(SequenceMarker.neutralize(prepared_release_title))
  end

  def ambiguous_title_alias_match?
    variants = SearchTitleVariantService.call(@book.title)
    return false if variants.length < 3

    !exact_normalized_title_match?(@book.title)
  end

  def extra_title_words?
    return false if @comic_issue_match
    return false unless comparable_titles.any? { |title| exact_normalized_title_match?(title, respect_apostrophe_boundaries: false) }

    raw_title = normalize_raw_release_title(@search_result.title)
    return true if conflicting_file_extension_for_book_type?(raw_title)
    return true if unprotected_audio_format_cue_for_non_audiobook?(raw_title)
    return true if unprotected_non_matching_format_cue?(raw_title)

    @observed_compact_series_positions = []
    @observed_series_positions_by_form = Hash.new { |h, k| h[k] = Set.new }
    @observed_series_bucket_results = {}
    explicitly_abridged = explicitly_abridged_release?(raw_title)
    cleaned, scene_group_vetoed, wrapper_usenet = cleaned_release_title_for_extra_words(raw_title, explicitly_abridged: explicitly_abridged)
    compact_series_positions = @observed_compact_series_positions.uniq
    series_form_conflict = @observed_series_positions_by_form.values.any? { |positions| positions.size > 1 }
    @observed_compact_series_positions = nil
    @observed_series_positions_by_form = nil
    @observed_series_bucket_results = nil
    return true if series_form_conflict || compact_series_positions.length > 1
    return true if scene_group_vetoed || vetoed_trailing_scene_group?(cleaned, usenet_wrapped: wrapper_usenet)
    return true if exposed_sequel_conflict?(cleaned)
    return true if conflicting_recorded_series_position?(cleaned, raw_title: raw_title, extra_observed_positions: compact_series_positions)
    return true if exposed_split_position_label?(cleaned, raw_title: raw_title)

    phrase_forms = TitleKey.new(SequenceMarker.neutralize(mask_validated_audiobook_bitrate_ranges(cleaned))).phrase_forms
    return false if phrase_forms.empty?
    return true if any_form_has_numbered_partial_chapter?(phrase_forms)
    return true if any_form_has_collection_phrase?(phrase_forms)

    noise_tokens = explicitly_abridged ? legacy_ignorable_release_tokens : ignorable_release_tokens
    return true if phrase_forms.all? { |form| leftover_title_tokens(form, noise_tokens: noise_tokens).any? }

    number_status = exposed_post_title_number_status(unwrap_non_year_four_digit_brackets(cleaned), raw_title: raw_title, extra_observed_positions: compact_series_positions)
    return true if number_status == :hard_conflict
    return true if !explicitly_abridged && number_status == :conflict && legacy_extra_title_words?(raw_title)

    false
  end

  def legacy_narrator_eligible_on_base?
    return @legacy_narrator_eligible_on_base unless @legacy_narrator_eligible_on_base.nil?

    cleaned = without_audiobook_file_count(
      strip_sequel_release_metadata(
        strip_author_credit(
          @search_result.title.to_s,
          author: @book.author,
          protected_title: @book.title
        ),
        preserve_title: @book.title
      )
    )
    cleaned = strip_matches_outside_spans(cleaned, BRACKETED_ARCHIVE_TAG)
    cleaned = strip_matches_outside_spans(cleaned, TRAILING_ZIP_EXTENSION)
    cleaned = strip_matches_outside_spans(cleaned, LEGACY_TRAILING_SCENE_GROUP)
    cleaned = strip_bracketed_narrator_credits(cleaned, legacy: true, allow_legacy_narrator_words: true)
    cleaned = strip_legacy_metadata_tags(cleaned)
    phrase_forms = TitleKey.new(SequenceMarker.neutralize(cleaned)).phrase_forms
    @legacy_narrator_eligible_on_base = phrase_forms.empty? ||
      phrase_forms.any? { |form| leftover_title_tokens(form, noise_tokens: legacy_ignorable_release_tokens).empty? }
  end

  def legacy_extra_title_words?(raw_title)
    cleaned, _vetoed = cleaned_release_title_for_extra_words(raw_title, explicitly_abridged: true, allow_legacy_narrator_words: true)
    phrase_forms = TitleKey.new(SequenceMarker.neutralize(cleaned)).phrase_forms
    return false if phrase_forms.empty?

    phrase_forms.all? { |form| leftover_title_tokens(form, noise_tokens: legacy_ignorable_release_tokens).any? }
  end

  def unwrap_non_year_four_digit_brackets(cleaned)
    normalized = gsub_outside_spans(cleaned, BRACKETED_FOUR_DIGIT_NUMBER) do |match|
      ascii_digits = TitleKey.normalize_decimal_digits(match[:digits])
      if ascii_digits.match?(PUBLICATION_YEAR_TOKEN)
        match[0]
      else
        " #{ascii_digits.to_i} "
      end
    end
    gsub_outside_spans(normalized, BRACKETED_ISBN_CANDIDATE) do |match|
      ascii_digits = TitleKey.normalize_decimal_digits(match[:digits])
      if valid_isbn_digits?(ascii_digits)
        stripped_bracket_replacement(normalized, *match.byteoffset(0))
      else
        match[0]
      end
    end
  end

  def exposed_sequel_conflict?(cleaned)
    normalized = unwrap_non_year_four_digit_brackets(cleaned)
    if QUANTITY_FIRST_MEDIA_LABEL.match?(normalized) || STANDALONE_DURATION_OR_BITRATE.match?(normalized)
      protected_spans = merge_spans(protected_title_spans(normalized))
      qty_spans = quantity_first_media_spans(normalized, protected_spans)
      bitrate_range_spans = if audiobook_bitrate_range_allowed? && VBR_BITRATE_RANGE.match?(normalized)
        validated_bitrate_range_spans(normalized, protected_spans)
      else
        []
      end
      dur_spans = STANDALONE_DURATION_OR_BITRATE.match?(normalized) ? quantity_first_media_spans(normalized, protected_spans, pattern: STANDALONE_DURATION_OR_BITRATE) : []
      normalized = mask_spans_preserving_bytes(normalized, merge_spans(qty_spans + bitrate_range_spans + dur_spans))
    end
    comparable_titles.all? do |title|
      SequenceMarker.conflict?(title, normalized) || linear_sequel_conflict?(title, normalized)
    end
  end

  def linear_sequel_conflict?(title, release_text)
    left_tokens = sequel_classification_tokens(title, preserve_title: title)
    right_tokens = sequel_classification_tokens(release_text, preserve_title: title)
    return false if left_tokens.empty? || right_tokens.empty?

    linear_phrase_sequel_conflict?(left_tokens, right_tokens) ||
      linear_phrase_sequel_conflict?(right_tokens, left_tokens) ||
      linear_bare_trailing_sequence_conflict?(left_tokens, right_tokens)
  end

  def strip_sequel_release_metadata(text, preserve_title:)
    dec = TitleKey.normalize_decimal_digits(text)
    return dec unless SEQUEL_RELEASE_METADATA.match?(dec)

    spans = if preserve_title.present?
      tokens = normalize_author_credit_marker_tokens(author_credit_byte_tokens(dec))
      merge_already_sorted_spans(
        match_sorted_phrase_byte_spans(tokens, author_credit_phrase_forms(preserve_title))
      )
    else
      []
    end
    gsub_outside_spans_with_spans(dec, SEQUEL_RELEASE_METADATA, spans) { " " }
  end

  def sequel_classification_tokens(text, preserve_title:)
    TitleKey.new(SequenceMarker.neutralize(strip_sequel_release_metadata(text, preserve_title: preserve_title))).canonical.split
  end

  def gsub_outside_spans_with_spans(source, pattern, sorted_spans)
    return source unless pattern.match?(source)

    span_index = 0
    source.gsub(pattern) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
        match[0]
      else
        yield(match)
      end
    end
  end

  def sequel_skip_tables(host)
    n = host.length
    skip_bitrate = Array.new(n + 1) { |i| i }
    (n - 2).downto(0) do |i|
      if host[i].match?(/\A\d{2,3}\z/) && host[i + 1].match?(/\Akbps\z/i)
        skip_bitrate[i] = skip_bitrate[i + 2]
      end
    end
    skip_lang = Array.new(n + 1) { |i| i }
    skip_release_tag = Array.new(n + 1) { |i| i }
    (n - 1).downto(0) do |i|
      skip_lang[i] = skip_lang[i + 1] if SEQUEL_LANGUAGE_TAG_WORDS.include?(host[i])
      skip_release_tag[i] = skip_release_tag[i + 1] if SEQUEL_RELEASE_TAG_WORDS.include?(host[i])
    end
    [ skip_bitrate, skip_lang, skip_release_tag ]
  end

  def linear_phrase_sequel_conflict?(phrase, host)
    return false if phrase.empty? || phrase.length > host.length

    short = phrase.join(" ").length < 4
    n = host.length
    skip_bitrate, skip_lang, skip_release_tag = sequel_skip_tables(host)

    phrase_explicit_vol = phrase.each_cons(2).any? { |w, num| w == SequenceMarker::NEUTRAL_MARKER && num.match?(/\A\d+\z/) }
    after_phrase_stub = phrase_explicit_vol ? [ SequenceMarker::NEUTRAL_MARKER, "1" ] : []
    token_cache = {}
    last_word = phrase.last
    found = false

    check_match = lambda do |host_last, ending|
      if host_last == last_word
        found = true
        linear_leading_sequel_at?(host, ending, nil, skip_bitrate, skip_lang, skip_release_tag, after_phrase_stub, token_cache)
      elsif host_last.start_with?(last_word)
        glued = host_last.delete_prefix(last_word)
        return true unless glued.match?(/\A\d+\z/)

        found = true
        linear_leading_sequel_at?(host, ending, glued, skip_bitrate, skip_lang, skip_release_tag, after_phrase_stub, token_cache)
      else
        true
      end
    end

    if short
      return false unless host[0, phrase.length - 1] == phrase[0...-1]
      return false unless check_match.call(host[phrase.length - 1], phrase.length)

      return found
    end

    if phrase.length == 1
      host.each_with_index do |word, idx|
        return false unless check_match.call(word, idx + 1)
      end
      return found
    end

    prefix = phrase[0...-1]
    p_len = prefix.length
    lps = kmp_prefix_table(prefix)
    matched = 0
    limit = n - 1
    i = 0
    while i < limit
      word = host[i]
      matched = lps[matched - 1] while matched.positive? && word != prefix[matched]
      matched += 1 if word == prefix[matched]
      if matched == p_len
        return false unless check_match.call(host[i + 1], i + 2)

        matched = lps[matched - 1]
      end
      i += 1
    end
    found
  end

  def linear_leading_sequel_at?(host, ending, glued_first, skip_bitrate, skip_lang, skip_release_tag, after_phrase_stub, token_cache)
    n = host.length
    pos = ending
    if glued_first
      if glued_first.match?(/\A\d{2,3}\z/) && pos < n && host[pos].match?(/\Akbps\z/i)
        glued_first = nil
        pos = skip_bitrate[pos + 1]
      end
    else
      pos = skip_bitrate[pos]
    end

    if glued_first
      return bounded_leading_sequel_token?(glued_first, after_phrase_stub)
    end
    return false if pos >= n
    return token_cache[pos] if token_cache.key?(pos)

    first = host[pos]
    result = if bounded_leading_sequel_token?(first, after_phrase_stub)
      true
    elsif SEQUEL_LANGUAGE_TAG_WORDS.include?(first) &&
        (num_pos = skip_lang[pos]) < n &&
        skip_release_tag[num_pos + 1] == n &&
        bounded_leading_sequel_token?(host[num_pos], after_phrase_stub)
      pair = [ first, host[num_pos] ]
      pair << host[num_pos + 1] if num_pos + 1 < n
      SequenceMarker.leading_sequel_numeral?(pair, after_phrase: after_phrase_stub)
    else
      tag_pos = skip_release_tag[pos]
      if tag_pos >= n
        false
      else
        tag_word = host[tag_pos]
        if tag_word.start_with?("第")
          if tag_word.match?(/\A第[ivxlcdm]{16}/i)
            false
          else
            window = [ tag_word ]
            window << host[tag_pos + 1] if tag_pos + 1 < n && !host[tag_pos + 1].match?(/\A[ivxlcdm]{16}/i)
            SequenceMarker.leading_sequel_numeral?(window, after_phrase: after_phrase_stub)
          end
        else
          after_phrase_stub.empty? &&
            tag_word == SequenceMarker::NEUTRAL_MARKER &&
            tag_pos + 1 < n &&
            host[tag_pos + 1].match?(/\A\d+\z/)
        end
      end
    end
    token_cache[pos] = result
  end

  def bounded_leading_sequel_token?(token, after_phrase_stub)
    return false if token.nil? || token.empty?

    if token.match?(/\A\d+\z/)
      return false if token.length == 4 && token.match?(SEQUEL_PUBLICATION_YEAR)

      return token.match?(/[1-9]/)
    end
    if (digits = token[/\A\d+/])
      return false if digits.length == 4 && digits.match?(SEQUEL_PUBLICATION_YEAR)
      return false if token.byteslice(digits.bytesize..).match?(/\A(?:st|nd|rd|th|kbps)\z/i)

      return digits.match?(/[1-9]/)
    end
    if token.start_with?("第")
      return false if token.match?(/\A第[ivxlcdm]{16}/i)

      return SequenceMarker.leading_sequel_numeral?([ token ], after_phrase: after_phrase_stub)
    end
    return false if token.match?(/\A[ivxlcdm]{16}/i)
    return false unless token.match?(/\A[ivxlcdm]{1,15}(?:\z|[^\p{ASCII}])/i)

    SequenceMarker.leading_sequel_numeral?([ token ], after_phrase: after_phrase_stub)
  end

  def linear_bare_trailing_sequence_conflict?(left, right)
    return false if left.empty? || left.length != right.length
    return false unless left[0...-1] == right[0...-1]

    left_num = canonical_trailing_sequel_number(left.last)
    right_num = canonical_trailing_sequel_number(right.last)
    left_num.present? && right_num.present? && left_num != right_num
  end

  def canonical_trailing_sequel_number(token)
    return nil unless token.match?(/\A(?:\d+|[ivxlcdm]{1,15})\z/i)
    return nil unless bounded_leading_sequel_token?(token, [])

    SequenceMarker.numbers("volume #{token}").first
  end

  def validated_bitrate_range_spans(source, protected_spans)
    series_offsets = if @book.series.present?
      first_title = protected_spans.first
      series_spans = merge_spans(phrase_spans_for_phrases(source, recorded_series_span_phrases))
      active_series_spans = first_title ? series_spans.reject { |s| spans_overlap?(s, first_title) } : series_spans
      active_series_spans.any? ? adjacent_series_position_offsets(source, active_series_spans) : EMPTY_SET
    else
      EMPTY_SET
    end

    spans = []
    span_index = 0
    source.scan(VBR_BITRATE_RANGE) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
      next if span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])

      lower = TitleKey.normalize_decimal_digits(match[:lower]).to_i
      upper = TitleKey.normalize_decimal_digits(match[:upper]).to_i
      next unless valid_bitrate_range?(lower, upper)

      win_start = [ span_start - 32, 0 ].max
      win_start += 1 while win_start < span_start && (source.getbyte(win_start) & 0xC0) == 0x80
      before_win = mask_spans_in_slice(source.byteslice(win_start...span_start), protected_spans, offset: win_start)
      next if series_offsets.include?(span_start) || before_win.match?(BITRATE_SEQUENCE_PRECEDER)

      spans << span
    end
    spans
  end

  def exposed_split_position_label?(source, raw_title: source)
    return true if (@parsed[:format] == :audiobook || @book.audiobook?) && multiple_unprotected_clocks?(source)

    has_ratio = SPLIT_POSITION_RATIO.match?(source)
    has_unit = SPLIT_MEDIA_UNIT_LABEL.match?(source)
    has_qty = QUANTITY_FIRST_MEDIA_LABEL.match?(source)
    has_bitrate_range = audiobook_bitrate_range_allowed? && VBR_BITRATE_RANGE.match?(source)
    protected_spans = nil
    unit_source = source
    if has_unit || has_qty || has_bitrate_range
      protected_spans = merge_spans(protected_metadata_spans(source))
      quantity_spans = has_qty ? quantity_first_media_spans(source, protected_spans) : []
      bitrate_spans = has_bitrate_range ? validated_bitrate_range_spans(source, protected_spans) : []
      unit_source = mask_spans_preserving_bytes(source, merge_spans(quantity_spans + bitrate_spans))
    end
    neutralized = SequenceMarker.neutralize(unit_source)
    has_explicit_seq = neutralized.include?("#{SequenceMarker::NEUTRAL_MARKER} ")
    return false unless has_ratio || has_unit || has_explicit_seq

    protected_spans ||= merge_spans(protected_metadata_spans(source)) if has_ratio
    if has_ratio
      usenet_span = usenet_subject_file_index_span(source, raw_title)
      ratio_exempt = usenet_span ? merge_spans(protected_spans + [ usenet_span ]) : protected_spans
      span_index = 0
      matched_ratio = false
      source.scan(SPLIT_POSITION_RATIO) do
        match = Regexp.last_match
        span_start, span_end = match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < ratio_exempt.length && ratio_exempt[span_index].end <= span.begin
        next if span_index < ratio_exempt.length && spans_overlap?(span, ratio_exempt[span_index])

        part = TitleKey.normalize_decimal_digits(match[:part] || match[:slash_part]).to_i
        total = TitleKey.normalize_decimal_digits(match[:total] || match[:slash_total]).to_i
        if part == 1 && total == 1
          after_ratio = ratio_continuation_window(source, span_end, protected_spans)
          prev_codec = preceding_codec_context?(source, span_start, protected_spans)
          next unless contradictory_ratio_continuation?(after_ratio, initial_prev_codec: prev_codec)
        end

        matched_ratio = true
        break
      end
      return true if matched_ratio
    end

    if has_unit
      series_offsets = recorded_series_position_offsets(unit_source)
      expected_series_position = recorded_series_position_tuple
      gap_series_offsets = expected_series_position.is_a?(Array) ? recorded_series_metadata_gap_offsets(unit_source) : EMPTY_SET
      span_index = 0
      matched_unit = false
      unit_source.scan(SPLIT_MEDIA_UNIT_LABEL) do
        match = Regexp.last_match
        span_start, span_end = match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
        next if span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])

        unit_down = match[:unit].downcase
        if SERIES_SEQUENCE_UNIT_WORDS.include?(unit_down)
          if series_offsets.include?(span_start)
            val_end = recorded_series_value_end(unit_source, span_end, match[:value], expected_series_position)
            next unless recorded_series_position_continues_into_range_or_list?(unit_source, val_end)
          elsif gap_series_offsets.include?(span_start) &&
              matches_recorded_series_position_value?(unit_source, span_end, match[:value], expected_series_position)
            val_end = recorded_series_value_end(unit_source, span_end, match[:value], expected_series_position)
            next unless recorded_series_position_continues_into_range_or_list?(unit_source, val_end)
          end
        end

        sep = match[:sep]
        bracket_delimited = sep.include?("]") || sep.include?(")")
        raw_value = match[:value]
        if raw_value.match?(/\A\p{Nd}+\z/)
          normalized_value = TitleKey.normalize_decimal_digits(raw_value)
          is_pub_year = normalized_value.match?(PUBLICATION_YEAR_TOKEN)
          next if unit_down == "pt" && is_pub_year
          next if unit_down == "chapters" && bracket_delimited && is_pub_year

          if is_pub_year && !SERIES_SEQUENCE_UNIT_WORDS.include?(unit_down)
            open_bracket = sep.match(/([\(\[])[^\(\[]*\z/)&.[](1)
            if open_bracket
              year_tail = source.byteslice(span_end, 96).to_s.scrub
              next if bracketed_year_metadata_tail?(year_tail, open_bracket: open_bracket)
              if !bracket_delimited && SPLIT_MEDIUM_UNIT_WORDS.include?(unit_down)
                win_start = [ span_start - 96, 0 ].max
                win_start += 1 while win_start < span_start && (unit_source.getbyte(win_start) & 0xC0) == 0x80
                before_slice = unit_source.byteslice(win_start...span_start)
                if unbracketed_source_qualified_unit?(before_slice, before_slice.bytesize, unit_down)
                  next if valid_source_qualified_year_tail?(year_tail, open_bracket: open_bracket)
                end
              end
            elsif !bracket_delimited && SPLIT_MEDIUM_UNIT_WORDS.include?(unit_down)
              win_start = [ span_start - 96, 0 ].max
              win_start += 1 while win_start < span_start && (unit_source.getbyte(win_start) & 0xC0) == 0x80
              before_slice = unit_source.byteslice(win_start...span_start)
              source_open = qualified_source_bracket_open(before_slice, before_slice.bytesize, unit_down)
              if source_open
                year_tail = source.byteslice(span_end, 96).to_s.scrub
                next if valid_source_qualified_year_tail?(year_tail, open_bracket: source_open)
              elsif unbracketed_source_qualified_unit?(before_slice, before_slice.bytesize, unit_down)
                after_year = ratio_continuation_window(unit_source, span_end, protected_spans)
                next unless contradictory_ratio_continuation?(after_year, closed_ratio: true, initial_unit: :none)
              end
            end
          end

          if SPLIT_MEDIUM_UNIT_WORDS.include?(unit_down) || (unit_down == "chapters" && bracket_delimited)
            tail = unit_source.byteslice(span_end, 32).to_s.scrub
            next if tail.match?(AUDIO_BITRATE_DURATION_FOLLOWER)
            next if bracket_delimited && !(normalized_value.length > 1 && normalized_value.start_with?("0")) && tail.match?(AUDIO_COMMA_DURATION_FOLLOWER)
            next if bracket_delimited && BARE_AUDIO_BITRATES.include?(normalized_value) && tail.match?(active_audio_format_follower)
            if SPLIT_MEDIUM_UNIT_WORDS.include?(unit_down) && normalized_value.to_i == 1 && (ratio_tail = tail.match(COMPLETE_RATIO_FOLLOWER))
              if TitleKey.normalize_decimal_digits(ratio_tail[:total]).to_i == 1
                after_ratio = ratio_continuation_window(unit_source, span_end + ratio_tail.byteoffset(0).last, protected_spans)
                prev_codec = preceding_codec_context?(unit_source, span_start, protected_spans)
                next unless contradictory_ratio_continuation?(after_ratio, initial_prev_codec: prev_codec)
              end
            end
          end
        elsif raw_value.length == 1 && raw_value.match?(/\A[A-Za-z]\z/)
          next if (unit_down == "pt" || unit_down == "chapters") && bracket_delimited
        else
          next unless compact_single_alpha_sequence_number?(raw_value.downcase.delete("-"))
        end

        matched_unit = true
        break
      end
      return true if matched_unit
    end

    if has_explicit_seq
      neutralized_protected = merge_spans(protected_metadata_spans(neutralized))
      neutralized_series_offsets = recorded_series_position_offsets(neutralized)
      expected_series_position = recorded_series_position_tuple
      neutralized_gap_offsets = expected_series_position.is_a?(Array) ? recorded_series_metadata_gap_offsets(neutralized) : EMPTY_SET
      span_index = 0
      extract_segment_numbers(neutralized).each do |entry|
        next unless entry[:explicit_sequence]

        span = entry[:span]
        span_index += 1 while span_index < neutralized_protected.length && neutralized_protected[span_index].end <= span.begin
        next if span_index < neutralized_protected.length && spans_overlap?(span, neutralized_protected[span_index])
        next if neutralized_series_offsets.include?(entry[:match_start]) &&
          !recorded_series_position_continues_into_range_or_list?(neutralized, span.end)
        next if neutralized_gap_offsets.include?(entry[:match_start]) &&
          entry[:tuple] == expected_series_position &&
          !recorded_series_position_continues_into_range_or_list?(neutralized, span.end)

        return true
      end
    end

    false
  end

  def recorded_series_position_offsets(source)
    active_series_spans = active_recorded_series_spans(source)
    active_series_spans.any? ? adjacent_series_position_offsets(source, active_series_spans) : EMPTY_SET
  end

  def recorded_series_metadata_gap_offsets(source)
    active_series_spans = active_recorded_series_spans(source)
    active_series_spans.any? ? metadata_gap_series_position_offsets(source, active_series_spans) : EMPTY_SET
  end

  def active_recorded_series_spans(source)
    return [] unless @book.series.present?

    series_span_phrases = recorded_series_span_phrases
    return [] if series_span_phrases.empty?

    title_spans = merge_spans(protected_title_spans(source))
    first_title_span = title_spans.first
    series_spans = merge_spans(phrase_spans_for_phrases(source, series_span_phrases))
    first_title_span ? series_spans.reject { |s| spans_overlap?(s, first_title_span) } : series_spans
  end

  def metadata_gap_series_position_offsets(source, active_series_spans)
    scanner = StringScanner.new(source)
    offsets = Set.new
    noise = ignorable_release_tokens
    bitrate_context_words = active_audio_bitrate_context_words
    active_series_spans.each do |span|
      next if span.end >= source.bytesize

      scanner.pos = span.end
      scanner.skip(SERIES_GAP_INTER_SEPARATOR)
      gap_state = { unit_counts: {}, clocks: 0, bare_bitrate: false, prev_codec: false }
      8.times do
        break if scanner.eos?

        if (bracket_seg = scanner.check(SERIES_GAP_BRACKET_SEGMENT))
          after_pos = scanner.pos + bracket_seg.bytesize
          after_seg = source.byteslice(after_pos, 64).to_s.scrub
          if valid_recorded_series_bracket_gap?(bracket_seg, gap_state, after_seg)
            scanner.pos = after_pos
            scanner.skip(SERIES_GAP_INTER_SEPARATOR)
            offsets << scanner.pos
            peek_pos = scanner.pos
            scanner.skip(SERIES_POSITION_SEPARATOR)
            offsets << scanner.pos if scanner.pos > peek_pos
            scanner.pos = peek_pos
            next
          end
        end

        scanner.skip(SERIES_POSITION_SEPARATOR)
        word_match = scanner.scan(SERIES_GAP_METADATA_WORD)
        break unless word_match

        word = TitleKey.new(word_match).canonical
        if valid_recorded_series_gap_token?(word, noise)
          gap_state[:prev_codec] = true if bitrate_context_words.include?(word)
        elsif word.match?(/\A\d+\z/) && !gap_state[:bare_bitrate] && BARE_AUDIO_BITRATES.include?(word)
          after_word = source.byteslice(scanner.pos, 64).to_s.scrub
          fmt_match = after_word.match(active_audio_format_follower)
          if gap_state[:prev_codec] || (fmt_match && !fmt_match[0].match?(/[\(\[\)\]]/))
            gap_state[:bare_bitrate] = true
            gap_state[:prev_codec] = false
          else
            break
          end
        else
          break
        end

        scanner.skip(SERIES_GAP_INTER_SEPARATOR)
        offsets << scanner.pos
        peek_pos = scanner.pos
        scanner.skip(SERIES_POSITION_SEPARATOR)
        offsets << scanner.pos if scanner.pos > peek_pos
        scanner.pos = peek_pos
      end
    end
    offsets
  end

  def valid_recorded_series_bracket_gap?(segment_text, gap_state, after_seg)
    return false if segment_text.match?(SERIES_GAP_FORBIDDEN_SEP)

    raw_tokens = segment_text.scan(/[\p{L}\p{N}]+/)
    return false if raw_tokens.empty?

    noise = ignorable_release_tokens
    return false if raw_tokens.any? do |raw_token|
      token = TitleKey.new(raw_token).canonical
      SERIES_SEQUENCE_UNIT_WORDS.include?(token) ||
        SPLIT_MEDIUM_UNIT_WORDS.include?(token) ||
        token == "abridged" ||
        token == "abr" ||
        token == SequenceMarker::NEUTRAL_MARKER ||
        (RELEASE_STOPWORDS.include?(token) && !noise.include?(token))
    end

    trial_state = {
      unit_counts: gap_state[:unit_counts].dup,
      clocks: gap_state[:clocks],
      bare_bitrate: gap_state[:bare_bitrate],
      prev_codec: gap_state[:prev_codec]
    }
    status = classify_ratio_bracket_segment(
      segment_text,
      trial_state,
      allow_year: true,
      next_has_codec: after_seg.match?(active_audio_format_follower)
    )
    return false unless status == :continue

    gap_state[:unit_counts] = trial_state[:unit_counts]
    gap_state[:clocks] = trial_state[:clocks]
    gap_state[:bare_bitrate] = trial_state[:bare_bitrate]
    gap_state[:prev_codec] = trial_state[:prev_codec]
    true
  end

  def recorded_series_value_end(source, span_end, raw_value, expected = nil)
    return span_end unless raw_value.match?(/\A\p{Nd}+\z/)

    tail = source.byteslice(span_end, 16).to_s.scrub
    if (frac_match = tail.match(/\A([.,])(\p{Nd}+)(?![\p{L}\p{N}])/))
      return span_end + frac_match.byteoffset(0).last if frac_match[1] == "."

      if expected.nil?
        return span_end + frac_match.byteoffset(0).last
      elsif expected.is_a?(Array)
        combined = "#{TitleKey.normalize_decimal_digits(raw_value)}.#{TitleKey.normalize_decimal_digits(frac_match[2])}"
        dec_match = combined.match(RECORDED_POSITION_DECIMAL)
        return span_end + frac_match.byteoffset(0).last if dec_match && build_position_tuple(dec_match) == expected
      end
    end

    span_end
  end

  def recorded_series_position_continues_into_range_or_list?(source, val_end)
    return false if val_end >= source.bytesize

    scanner = StringScanner.new(source)
    scanner.pos = val_end
    next_val = nil
    if scanner.scan(RECORDED_SERIES_POSITION_WORD_CONT) &&
        RECORDED_SERIES_RANGE_CONNECTORS.include?(TitleKey.new(scanner[:sep]).canonical)
      next_val = scanner[:val]
    else
      scanner.pos = val_end
      next_val = scanner[:val] if scanner.scan(RECORDED_SERIES_POSITION_SYMBOL_CONT)
    end
    return false unless next_val

    after_val = source.byteslice(scanner.pos, 64).to_s.scrub
    if next_val.match?(/\A\p{Nd}+\z/)
      digits = TitleKey.normalize_decimal_digits(next_val)
      return false if after_val.match?(/\A:\p{Nd}\p{Nd}/) || after_val.match?(BITRATE_RANGE_FOLLOWER)
      return false if after_val.match?(AUDIO_BITRATE_DURATION_FOLLOWER) || after_val.match?(FILE_OR_TRACK_UNIT_FOLLOWER)
      return false if !(digits.length > 1 && digits.start_with?("0")) && after_val.match?(AUDIO_COMMA_DURATION_FOLLOWER)
      return false if digits.match?(PUBLICATION_YEAR_TOKEN) || valid_isbn_digits?(digits)
      return false if BARE_AUDIO_BITRATES.include?(digits) && after_val.match?(active_audio_format_follower)
    elsif next_val.length == 1 && next_val.match?(/\A[ivx]\z/i) && after_val.match?(/\A\.\s*\p{Lu}/)
      return false
    end

    true
  end

  def valid_recorded_series_gap_token?(word, noise)
    return false if word.empty? || word.length == 1
    return false if word.match?(/\A\d+\z/) || word.match?(TRACK_COUNT_ROMAN_TOKEN)
    return false if SERIES_SEQUENCE_UNIT_WORDS.include?(word) || SPLIT_MEDIUM_UNIT_WORDS.include?(word)
    return false if word == "abridged" || word == "abr" || word == SequenceMarker::NEUTRAL_MARKER

    noise.include?(word) || word.match?(COMPACT_AUDIO_TECH_TOKEN)
  end

  def matches_recorded_series_position_value?(source, span_end, raw_value, expected)
    return false unless expected.is_a?(Array)

    if raw_value.match?(/\A\p{Nd}+\z/)
      digits = TitleKey.normalize_decimal_digits(raw_value)
      tail = source.byteslice(span_end, 16).to_s.scrub
      if (frac_match = tail.match(/\A([.,])(\p{Nd}+)(?![\p{L}\p{N}])/))
        combined = "#{digits}.#{TitleKey.normalize_decimal_digits(frac_match[2])}"
        dec_match = combined.match(RECORDED_POSITION_DECIMAL)
        return dec_match ? build_position_tuple(dec_match) == expected : false
      end
      return [ digits.to_i ] == expected
    end

    neutralized_val = SequenceMarker.neutralize("volume #{raw_value}")
    if (num_match = neutralized_val.match(/\Avolume (\d+)\z/))
      return [ num_match[1].to_i ] == expected
    end

    false
  end

  def preceding_codec_context?(source, span_start, protected_spans = nil)
    return false if span_start <= 0

    win_start = [ span_start - 96, 0 ].max
    if protected_spans&.any?
      idx = protected_spans.bsearch_index { |span| span.end > span_start }
      last_before = idx ? (idx.positive? ? protected_spans[idx - 1] : nil) : protected_spans.last
      win_start = last_before.end if last_before && last_before.end > win_start
    end
    win_start += 1 while win_start < span_start && (source.getbyte(win_start) & 0xC0) == 0x80
    return false if win_start >= span_start

    preceding_codec_in_gap?(source.byteslice(win_start...span_start))
  end

  def preceding_codec_in_gap?(slice)
    return false if slice.nil? || slice.empty?

    tail = slice
    last_reset_end = nil
    tail.scan(PRECEDING_CODEC_RESET_SEP) { last_reset_end = Regexp.last_match.byteoffset(0).last }
    tail = tail.byteslice(last_reset_end..) if last_reset_end
    return false if tail.nil? || tail.empty?

    tokens = tail.scan(/[\p{L}\p{N}]+/)
    return false if tokens.empty?

    noise = ignorable_release_tokens
    bitrate_context_words = active_audio_bitrate_context_words
    tokens.reverse_each do |raw_token|
      token = TitleKey.new(raw_token).canonical
      return false if token.empty?
      return true if bitrate_context_words.include?(token)
      next if token.match?(PUBLICATION_YEAR_TOKEN)
      return false if token.match?(/\d/) || token.length == 1 || token.match?(TRACK_COUNT_ROMAN_TOKEN)
      return false if SPLIT_MEDIUM_UNIT_WORDS.include?(token) || SERIES_SEQUENCE_UNIT_WORDS.include?(token)
      return false unless noise.include?(token)
    end
    false
  end

  def ratio_continuation_window(source, span_end, sorted_spans, limit: 256)
    window_end = [ span_end + limit, source.bytesize ].min
    next_span = sorted_spans.bsearch { |span| span.begin >= span_end }
    window_end = [ window_end, next_span.begin ].min if next_span
    return "" if window_end <= span_end

    source.byteslice(span_end...window_end).to_s.scrub
  end

  def ratio_unit_family(unit)
    return nil if unit.nil? || unit.empty?

    unit_down = unit.downcase
    if unit_down.start_with?("t")
      :track
    elsif unit_down == "chapters"
      :chapter
    elsif unit_down.start_with?("c", "d")
      :disc
    else
      :file
    end
  end

  def matching_ratio_brackets?(match)
    main_ok = (match[:open] == "(" && match[:close] == ")") || (match[:open] == "[" && match[:close] == "]")
    return false unless main_ok
    return true unless match[:pre_open]

    (match[:pre_open] == "(" && match[:pre_close] == ")") || (match[:pre_open] == "[" && match[:pre_close] == "]")
  end

  def complete_ratio_unit_family(match)
    inner = []
    inner << ratio_unit_family(match[:lead_unit])
    inner << ratio_unit_family(match[:trail_unit]) if match.names.include?("trail_unit")
    inner.compact!
    inner.uniq!
    return :conflict if inner.length > 1
    return inner.first if inner.any?

    match.names.include?("pre_unit") ? ratio_unit_family(match[:pre_unit]) : nil
  end

  def complete_ratio_match_count(match)
    return nil if signed_ratio_separator?(match[:lead_sep]) || signed_ratio_separator?(match[:of_sep])

    part = TitleKey.normalize_decimal_digits(match[:part] || match[:slash_part]).to_i
    total = TitleKey.normalize_decimal_digits(match[:total] || match[:slash_total]).to_i
    if match[:range_start]
      start = TitleKey.normalize_decimal_digits(match[:range_start]).to_i
      family = complete_ratio_unit_family(match)
      return nil if family.nil? || family == :conflict
      return total if start == 1 && part == total && total >= 1

      nil
    elsif part == 1 && total == 1
      1
    end
  end

  def signed_ratio_separator?(sep)
    return false if sep.nil? || sep.empty?
    return true if sep.end_with?("\u2212")

    sep.length >= 2 && sep.match?(/[\-\u2010-\u2015\u2212]\z/)
  end

  def contradictory_ratio_continuation?(after_ratio, closed_ratio: false, initial_unit: nil, initial_count: 1, initial_bare_bitrate: false, initial_prev_codec: false)
    return true if initial_unit == :conflict

    rest = after_ratio
    closed = closed_ratio
    state = {
      unit_counts: initial_unit == :none ? {} : (initial_unit ? { initial_unit => initial_count } : { disc: 1 }),
      clocks: 0,
      bare_bitrate: initial_bare_bitrate,
      prev_codec: initial_prev_codec,
      carried_codec: initial_prev_codec
    }
    12.times do
      if (slash_bracket = rest.match(RATIO_SLASH_BRACKET_SEGMENT))
        matching_brackets = (slash_bracket[:open] == "(" && slash_bracket[:close] == ")") ||
          (slash_bracket[:open] == "[" && slash_bracket[:close] == "]")
        if matching_brackets
          state[:prev_codec] = false
          state[:carried_codec] = false
          after_segment = rest.byteslice(slash_bracket.byteoffset(0).last..)
          status = classify_ratio_bracket_segment(
            slash_bracket[:bracket_meta],
            state,
            allow_year: true,
            next_has_codec: after_segment.match?(active_audio_format_follower)
          )
          return true if status == :contradictory
          return false if status == :stop

          rest = after_segment
          closed = true
          next
        end
      end

      if (clock_match = rest.match(RATIO_SLASH_CLOCK_SEGMENT))
        bracketed_target = clock_match[:slash_sep].include?("[") || clock_match[:slash_sep].include?("(")
        has_closed_boundary = closed || clock_match[:slash_prefix].include?("]") || clock_match[:slash_prefix].include?(")")
        has_space = clock_match[:slash_prefix].match?(/\s/)
        return true unless has_space || has_closed_boundary || bracketed_target

        state[:clocks] += 1
        return true if state[:clocks] > 1

        rest = rest.byteslice(clock_match.byteoffset(0).last..)
        closed = true
        state[:prev_codec] = false
        next
      end

      if (date_match = rest.match(RATIO_SLASH_DATE_SEGMENT))
        matching_brackets = (date_match[:date_open] == "(" && date_match[:date_close] == ")") ||
          (date_match[:date_open] == "[" && date_match[:date_close] == "]")
        if matching_brackets && valid_bracketed_date_match?(date_match)
          rest = rest.byteslice(date_match.byteoffset(0).last..)
          closed = true
          state[:prev_codec] = false
          next
        end
      end

      cont = rest.match(RATIO_CONTINUATION_FOLLOWER)
      if cont
        raw_num = cont[:slash_num] || cont[:next_num]
        if raw_num.nil? && cont[:of_num]
          after_of = rest.byteslice(cont.byteoffset(0).last..)
          of_num = TitleKey.normalize_decimal_digits(cont[:of_num])
          if (unit_match = after_of.match(AUDIO_BITRATE_DURATION_FOLLOWER))
            rest = after_of.byteslice(unit_match.byteoffset(0).last..)
            closed = true
            state[:prev_codec] = false
            next
          end
          if !(of_num.length > 1 && of_num.start_with?("0")) && (comma_match = after_of.match(AUDIO_COMMA_DURATION_FOLLOWER))
            rest = after_of.byteslice(comma_match.byteoffset(0).last..)
            closed = true
            state[:prev_codec] = false
            next
          end
          return true
        end
        return true unless raw_num

        next_num = TitleKey.normalize_decimal_digits(raw_num)
        after_next = rest.byteslice(cont.byteoffset(0).last..)
        bracketed_target = cont[:slash_num] && (cont[:slash_sep].include?("[") || cont[:slash_sep].include?("("))
        has_closed_boundary = closed || (cont[:slash_num] && (cont[:slash_prefix].include?("]") || cont[:slash_prefix].include?(")")))
        has_space = cont[:slash_num] && cont[:slash_prefix].match?(/\s/)
        unclosed_same_bracket = cont[:slash_num] &&
          !bracketed_target && !has_closed_boundary &&
          after_next.match?(/\A[\s._\-\u2010-\u2015\u2212]*[\)\]]/)

        if (unit_match = after_next.match(AUDIO_BITRATE_DURATION_FOLLOWER))
          return true if cont[:slash_num] && !(has_space || has_closed_boundary || bracketed_target)

          rest = after_next.byteslice(unit_match.byteoffset(0).last..)
          closed = true
          state[:prev_codec] = false
          next
        end

        if !(next_num.length > 1 && next_num.start_with?("0")) && (comma_match = after_next.match(AUDIO_COMMA_DURATION_FOLLOWER))
          return true if cont[:slash_num] && !(has_space || has_closed_boundary || bracketed_target)

          rest = after_next.byteslice(comma_match.byteoffset(0).last..)
          closed = true
          state[:prev_codec] = false
          next
        end

        if (media_match = after_next.match(FILE_OR_TRACK_UNIT_FOLLOWER))
          return true if cont[:slash_num] && !(has_space || has_closed_boundary || bracketed_target)

          unit_down = media_match[:unit].downcase
          unless SINGULAR_DISC_UNIT_WORDS.include?(unit_down) &&
              (next_num.match?(PUBLICATION_YEAR_TOKEN) || valid_isbn_digits?(next_num))
            unit_family = ratio_unit_family(unit_down)
            count = next_num.to_i
            return true if count <= 0
            return true if state[:unit_counts].key?(unit_family) && state[:unit_counts][unit_family] != count

            state[:unit_counts][unit_family] = count
          end
          rest = after_next.byteslice(media_match.byteoffset(0).last..)
          closed = true
          state[:prev_codec] = false
          next
        end

        if BARE_AUDIO_BITRATES.include?(next_num)
          if cont[:next_sep]&.match?(RATIO_CODEC_RESET_SEP) || (cont[:slash_num] && state[:carried_codec])
            state[:prev_codec] = false
            state[:carried_codec] = false
          end
          fmt_match = after_next.match(active_audio_format_follower)
          if fmt_match || state[:prev_codec]
            return true if state[:bare_bitrate]
            return true if cont[:slash_num] && !(has_space || has_closed_boundary || bracketed_target)

            state[:bare_bitrate] = true
            if fmt_match && !fmt_match[0].match?(/[\(\[\)\]]/)
              rest = after_next.byteslice(fmt_match.byteoffset(0).last..)
              state[:prev_codec] = true
              state[:carried_codec] = false
            else
              rest = after_next
              state[:prev_codec] = false
              state[:carried_codec] = false
            end
            closed = true
            next
          end
        end

        if next_num.match?(PUBLICATION_YEAR_TOKEN)
          return true if cont[:slash_num] && (!(has_space || bracketed_target) || unclosed_same_bracket)

          if (date_tail = after_next.match(ISO_DATE_TAIL_AFTER_YEAR))
            month = TitleKey.normalize_decimal_digits(date_tail[:month]).to_i
            day = TitleKey.normalize_decimal_digits(date_tail[:day]).to_i
            return true unless Date.valid_date?(next_num.to_i, month, day)

            rest = after_next.byteslice(date_tail.byteoffset(0).last..)
            state[:prev_codec] = false
            state[:carried_codec] = false
          else
            rest = after_next
            if cont[:slash_num] || cont[:next_sep]&.match?(RATIO_CODEC_RESET_SEP)
              state[:prev_codec] = false
              state[:carried_codec] = false
            end
          end
          closed = true
          next
        end

        return true
      end

      meta_match = rest.match(RATIO_SLASH_META_SEGMENT)
      if meta_match
        state[:prev_codec] = false
        state[:carried_codec] = false
        segment_text = meta_match[:bracket_meta] || meta_match[:word_meta]
        after_segment = rest.byteslice(meta_match.byteoffset(0).last..)
        status = classify_ratio_bracket_segment(
          segment_text,
          state,
          allow_year: true,
          next_has_codec: after_segment.match?(active_audio_format_follower)
        )
        return true if status == :contradictory
        return false if status == :stop

        rest = after_segment
        closed = true
        next
      end

      adj_meta = rest.match(RATIO_ADJACENT_META_SEGMENT)
      if adj_meta
        if adj_meta[:adj_sep].match?(RATIO_CODEC_RESET_SEP)
          state[:prev_codec] = false
          state[:carried_codec] = false
        end
        after_segment = rest.byteslice(adj_meta.byteoffset(0).last..)
        status = classify_ratio_bracket_segment(
          adj_meta[:bracket_meta],
          state,
          allow_year: true,
          next_has_codec: after_segment.match?(active_audio_format_follower)
        )
        return true if status == :contradictory
        return false if status == :stop

        rest = after_segment
        closed = true
        next
      end

      adj_word = rest.match(RATIO_ADJACENT_WORD_SEGMENT)
      return false unless adj_word

      consumed_word = false
      while adj_word
        word_down = TitleKey.new(adj_word[:word_meta]).canonical
        break unless !word_down.empty? &&
          (ignorable_release_tokens.include?(word_down) || word_down.match?(COMPACT_AUDIO_TECH_TOKEN))

        if adj_word[:adj_sep].match?(RATIO_CODEC_RESET_SEP)
          state[:prev_codec] = false
          state[:carried_codec] = false
        end
        if active_audio_bitrate_context_words.include?(word_down)
          state[:prev_codec] = true
          state[:carried_codec] = false
        end
        rest = rest.byteslice(adj_word.byteoffset(0).last..)
        consumed_word = true
        break if rest.empty?

        adj_word = rest.match(RATIO_ADJACENT_WORD_SEGMENT)
      end
      return false unless consumed_word

      closed = true
    end
    true
  end

  def classify_ratio_bracket_segment(segment_text, state, allow_year: false, next_has_codec: false)
    if allow_year && segment_text.match?(EMPTY_BRACKET_SEGMENT)
      state[:prev_codec] = false
      return :continue
    end

    working = segment_text
    return :contradictory if working.match?(SIGNED_NEGATIVE_NUMBER)

    if INNER_CLOCK_DURATION_TOKEN.match?(working)
      working = working.gsub(INNER_CLOCK_DURATION_TOKEN) do
        state[:clocks] += 1
        " "
      end
      return :contradictory if state[:clocks] > 1
    end

    if INLINE_DATE_TOKEN.match?(working)
      working = working.gsub(INLINE_DATE_TOKEN) do
        valid_bracketed_date_match?(Regexp.last_match) ? " " : Regexp.last_match[0]
      end
    end

    if STANDALONE_DURATION_OR_BITRATE.match?(working)
      working = working.gsub(STANDALONE_DURATION_OR_BITRATE) do
        match = Regexp.last_match
        if match[:comma_whole]
          normalized_whole = TitleKey.normalize_decimal_digits(match[:comma_whole])
          normalized_whole.length > 1 && normalized_whole.start_with?("0") ? match[0] : " "
        else
          " "
        end
      end
    end

    if BRACKETED_RATIO_TAG.match?(working)
      conflict = false
      working = working.gsub(BRACKETED_RATIO_TAG) do
        match = Regexp.last_match
        next match[0] unless matching_ratio_brackets?(match)

        count = complete_ratio_match_count(match)
        next match[0] unless count

        family = complete_ratio_unit_family(match) || :disc
        if family == :conflict || (state[:unit_counts].key?(family) && state[:unit_counts][family] != count)
          conflict = true
          match[0]
        else
          state[:unit_counts][family] = count
          " "
        end
      end
      return :contradictory if conflict
    end

    if SINGLE_FILE_STRUCTURE_TAG.match?(working)
      conflict = false
      working = working.gsub(SINGLE_FILE_STRUCTURE_TAG) do
        if state[:unit_counts].key?(:file) && state[:unit_counts][:file] != 1
          conflict = true
          Regexp.last_match[0]
        else
          state[:unit_counts][:file] = 1
          " "
        end
      end
      return :contradictory if conflict
    end

    if AUDIOBOOK_MEDIA_COUNT_TAG.match?(working)
      conflict = false
      working = working.gsub(AUDIOBOOK_MEDIA_COUNT_TAG) do
        match = Regexp.last_match
        span_start = match.byteoffset(0).first
        if preceded_by_decimal_prefix?(working, span_start)
          match[0]
        else
          count_digits = TitleKey.normalize_decimal_digits(match[:count])
          unit_down = match[:unit].downcase
          if SINGULAR_DISC_UNIT_WORDS.include?(unit_down) &&
              (count_digits.match?(PUBLICATION_YEAR_TOKEN) || valid_isbn_digits?(count_digits))
            " "
          else
            count = count_digits.to_i
            family = ratio_unit_family(unit_down)
            if count <= 0 || (state[:unit_counts].key?(family) && state[:unit_counts][family] != count)
              conflict = true
              match[0]
            else
              state[:unit_counts][family] = count
              " "
            end
          end
        end
      end
      return :contradictory if conflict
    end

    tokens = TitleKey.new(working).canonical.split
    if tokens.empty?
      state[:prev_codec] = false
      return :continue
    end

    noise = ignorable_release_tokens
    bitrate_context_words = active_audio_bitrate_context_words
    segment_has_codec = tokens.any? { |t| bitrate_context_words.include?(t) }
    segment_bitrate_codec = segment_has_codec && codec_adjacent_bare_bitrate?(working)
    has_codec = segment_bitrate_codec || state[:prev_codec] || next_has_codec
    has_unexplained_number = false
    has_non_metadata_word = false
    tokens.each do |t|
      if t.match?(/\A\d+\z/)
        if allow_year && t.match?(PUBLICATION_YEAR_TOKEN)
          next
        elsif valid_isbn_digits?(t)
          next
        elsif has_codec && !state[:bare_bitrate] && BARE_AUDIO_BITRATES.include?(t)
          state[:bare_bitrate] = true
          next
        else
          has_unexplained_number = true
        end
      elsif t.length == 1 || t.match?(TRACK_COUNT_ROMAN_TOKEN)
        has_unexplained_number = true
      elsif noise.include?(t) || RELEASE_STOPWORDS.include?(t) || t.match?(COMPACT_AUDIO_TECH_TOKEN)
        next
      else
        has_non_metadata_word = true
      end
    end

    return :stop if has_non_metadata_word
    return :contradictory if has_unexplained_number

    last_reset_end = nil
    working.scan(PRECEDING_CODEC_RESET_SEP) { last_reset_end = Regexp.last_match.byteoffset(0).last }
    if last_reset_end
      after_reset_tokens = TitleKey.new(working.byteslice(last_reset_end..)).canonical.split
      state[:prev_codec] = after_reset_tokens.any? { |t| bitrate_context_words.include?(t) }
      state[:carried_codec] = false
    elsif segment_has_codec
      state[:prev_codec] = true
      state[:carried_codec] = false
    elsif !working.equal?(segment_text) ||
        tokens.any? { |t| t.match?(/\A\d+\z/) && !(allow_year && t.match?(PUBLICATION_YEAR_TOKEN)) }
      state[:prev_codec] = false
      state[:carried_codec] = false
    end
    :continue
  end

  def contradictory_complete_ratio?(source)
    return false unless BRACKETED_RATIO_TAG.match?(source) || UNBRACKETED_MEDIA_RATIO_TAG.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    [ [ BRACKETED_RATIO_TAG, true ], [ UNBRACKETED_MEDIA_RATIO_TAG, false ] ].any? do |pattern, bracketed|
      next false unless pattern.match?(source)

      span_index = 0
      found = false
      source.scan(pattern) do
        match = Regexp.last_match
        span_start, span_end = match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
        next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
        if bracketed
          next unless matching_ratio_brackets?(match)
        end

        count = complete_ratio_match_count(match)
        next unless count

        initial_unit = complete_ratio_unit_family(match)
        after_ratio = ratio_continuation_window(source, span_end, sorted_spans)
        prev_codec = preceding_codec_context?(source, span_start, sorted_spans)
        if contradictory_ratio_continuation?(after_ratio, closed_ratio: bracketed, initial_unit: initial_unit, initial_count: count, initial_prev_codec: prev_codec)
          found = true
          break
        end
      end
      found
    end
  end

  def conflicting_audiobook_media_counts?(source)
    has_media = AUDIOBOOK_MEDIA_COUNT_TAG.match?(source) ||
      SINGLE_FILE_STRUCTURE_TAG.match?(source) ||
      MULTI_FILE_STRUCTURE_TAG.match?(source) ||
      BRACKETED_RATIO_TAG.match?(source) ||
      UNBRACKETED_MEDIA_RATIO_TAG.match?(source)
    return false unless has_media

    sorted_spans = merge_spans(protected_title_spans(source))
    excluded_media_spans = sorted_spans.dup
    if INNER_CLOCK_DURATION_TOKEN.match?(source)
      source.scan(INNER_CLOCK_DURATION_TOKEN) do
        s, e = Regexp.last_match.byteoffset(0)
        excluded_media_spans << (s...e)
      end
    end
    if INLINE_DATE_TOKEN.match?(source)
      source.scan(INLINE_DATE_TOKEN) do
        match = Regexp.last_match
        next unless valid_bracketed_date_match?(match)

        s, e = match.byteoffset(0)
        excluded_media_spans << (s...e)
      end
    end
    excluded_media_spans = merge_spans(excluded_media_spans)
    usenet_span = usenet_subject_file_index_span(source, source)
    unit_counts = {}
    seen_multi_file = false

    record_count = lambda do |family, count|
      return true if count <= 0
      return true if family == :file && count == 1 && seen_multi_file
      return true if unit_counts.key?(family) && unit_counts[family] != count

      unit_counts[family] = count
      false
    end

    if MULTI_FILE_STRUCTURE_TAG.match?(source)
      span_index = 0
      source.scan(MULTI_FILE_STRUCTURE_TAG) do
        span_start, span_end = Regexp.last_match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
        next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])

        seen_multi_file = true
        break
      end
    end

    if SINGLE_FILE_STRUCTURE_TAG.match?(source)
      span_index = 0
      source.scan(SINGLE_FILE_STRUCTURE_TAG) do
        span_start, span_end = Regexp.last_match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
        next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
        return true if record_count.call(:file, 1)
      end
    end

    [ [ BRACKETED_RATIO_TAG, true ], [ UNBRACKETED_MEDIA_RATIO_TAG, false ] ].each do |pattern, bracketed|
      next unless pattern.match?(source)

      span_index = 0
      source.scan(pattern) do
        match = Regexp.last_match
        span_start, span_end = match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
        next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
        if bracketed
          next unless matching_ratio_brackets?(match)
          next if usenet_span && spans_overlap?(span, usenet_span)
          next if preceded_by_yenc_prefix?(source, span_start)
        end

        count = complete_ratio_match_count(match)
        next unless count

        family = complete_ratio_unit_family(match)
        return true if family == :conflict
        next unless family
        return true if record_count.call(family, count)
      end
    end

    if AUDIOBOOK_MEDIA_COUNT_TAG.match?(source)
      span_index = 0
      source.scan(AUDIOBOOK_MEDIA_COUNT_TAG) do
        match = Regexp.last_match
        span_start, span_end = match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < excluded_media_spans.length && excluded_media_spans[span_index].end <= span.begin
        next if span_index < excluded_media_spans.length && spans_overlap?(span, excluded_media_spans[span_index])
        next if preceded_by_decimal_prefix?(source, span_start)

        count_digits = TitleKey.normalize_decimal_digits(match[:count])
        unit_down = match[:unit].downcase
        next if SINGULAR_DISC_UNIT_WORDS.include?(unit_down) &&
          (count_digits.match?(PUBLICATION_YEAR_TOKEN) || valid_isbn_digits?(count_digits))

        count = count_digits.to_i
        family = ratio_unit_family(unit_down)
        return true if record_count.call(family, count)
      end
    end

    false
  end

  def preceded_by_decimal_prefix?(source, byte_offset)
    return false if byte_offset < 2

    sep_byte = source.getbyte(byte_offset - 1)
    return false unless sep_byte == 46 || sep_byte == 44

    win_start = [ byte_offset - 6, 0 ].max
    win_start += 1 while win_start < byte_offset - 1 && (source.getbyte(win_start) & 0xC0) == 0x80
    source.byteslice(win_start...(byte_offset - 1)).match?(/\p{Nd}\z/)
  end

  def preceded_by_negative_sign?(source, byte_offset)
    return false if byte_offset <= 0

    win_start = [ byte_offset - 6, 0 ].max
    win_start += 1 while win_start < byte_offset && (source.getbyte(win_start) & 0xC0) == 0x80
    slice = source.byteslice(win_start...byte_offset)
    return true if slice.match?(/\u2212[.,]?\z/)

    (win_start.zero? && slice.match?(/\A-[.,]?\z/)) || slice.match?(/[\s#\(\[:;,]\-[.,]?\z/)
  end

  def codec_adjacent_bare_bitrate?(text)
    normalized = TitleKey.normalize_decimal_digits(text)
    pattern = (@parsed[:format] == :audiobook || @book.audiobook?) ? AUDIOBOOK_BARE_BITRATE_WITH_CODEC : YEAR_TAIL_BARE_BITRATE_WITH_CODEC
    normalized.match?(pattern)
  end

  def active_audio_format_follower
    (@parsed[:format] == :audiobook || @book.audiobook?) ? AUDIOBOOK_FORMAT_FOLLOWER : AUDIO_FORMAT_FOLLOWER
  end

  def active_audio_format_preceder
    (@parsed[:format] == :audiobook || @book.audiobook?) ? AUDIOBOOK_FORMAT_PRECEDER : AUDIO_FORMAT_PRECEDER
  end

  def active_audio_bitrate_context_words
    (@parsed[:format] == :audiobook || @book.audiobook?) ? AUDIOBOOK_BITRATE_CONTEXT_WORDS : AUDIO_BITRATE_CONTEXT_WORDS
  end

  def preceded_by_yenc_prefix?(source, byte_offset)
    return false if byte_offset < 4

    pos = byte_offset
    while pos > 0
      b = source.getbyte(pos - 1)
      break unless b == 32 || (b >= 9 && b <= 13)

      pos -= 1
    end
    win_start = [ pos - 16, 0 ].max
    win_start += 1 while win_start < pos && (source.getbyte(win_start) & 0xC0) == 0x80
    source.byteslice(win_start...pos).match?(USENET_YENC_PREFIX)
  end

  def ignorable_slash_metadata_segment?(text, allow_year: false)
    return true if allow_year && text.match?(EMPTY_BRACKET_SEGMENT)

    return false if text.match?(SIGNED_NEGATIVE_NUMBER)

    stripped = text.gsub(STANDALONE_DURATION_OR_BITRATE, " ")
    had_audio_quantity = stripped != text
    tokens = TitleKey.new(stripped).canonical.split
    return had_audio_quantity if tokens.empty?
    return true if allow_year && !had_audio_quantity && tokens.length == 1 && tokens.first.match?(PUBLICATION_YEAR_TOKEN)

    noise = ignorable_release_tokens
    bitrate_context_words = active_audio_bitrate_context_words
    has_codec = tokens.any? { |t| bitrate_context_words.include?(t) } && codec_adjacent_bare_bitrate?(stripped)
    seen_bitrate = false
    tokens.all? do |t|
      if noise.include?(t) ||
          RELEASE_STOPWORDS.include?(t) ||
          t.match?(COMPACT_AUDIO_TECH_TOKEN) ||
          (allow_year && t.match?(PUBLICATION_YEAR_TOKEN))
        true
      elsif has_codec && !seen_bitrate && BARE_AUDIO_BITRATES.include?(t)
        seen_bitrate = true
        true
      else
        false
      end
    end
  end

  def usenet_subject_file_index_span(source, raw_title)
    usenet_match = source.match(USENET_SUBJECT_FILE_INDEX)
    return nil unless usenet_match

    open_quote = usenet_match[:quote]
    closing_quote = USENET_CLOSING_QUOTES[open_quote]
    raw_match = raw_title.match(USENET_SUBJECT_FILE_INDEX)
    return nil unless raw_match && closing_quote

    is_single_quote = open_quote == "'" || open_quote == "‘"
    after_open = raw_title.byteslice(raw_match.byteoffset(0).last..)
    return nil if after_open.nil? || after_open.empty?

    chars = after_open.chars
    depth = 0
    byte_pos = 0
    candidate_byte_end = nil
    candidate_needs_suffix_check = false
    chars.each_with_index do |ch, index|
      byte_pos += ch.bytesize
      if ch == "(" || ch == "["
        depth += 1
      elsif (ch == ")" || ch == "]") && depth.positive?
        depth -= 1
      elsif ch == closing_quote && depth.zero?
        next_ch = chars[index + 1]
        if next_ch.nil? || !next_ch.match?(/[[:alnum:]]/)
          prev_ch = index.positive? ? chars[index - 1] : nil
          candidate_byte_end = byte_pos
          candidate_needs_suffix_check = is_single_quote && !prev_ch.nil? && prev_ch.match?(/[sS]/) && !next_ch.nil?
        end
      end
    end
    return nil unless candidate_byte_end

    if candidate_needs_suffix_check
      after_close = after_open.byteslice(candidate_byte_end..)
      return nil unless usenet_closing_quote_metadata_suffix?(after_close, raw_title: raw_title)
    end

    0...usenet_match.byteoffset(0).last
  end

  def gap_mask_spans_with_recorded_series(source, base_spans)
    series_span_phrases = recorded_series_span_phrases
    return base_spans if series_span_phrases.empty?

    series_spans = phrase_spans_for_phrases(source, series_span_phrases)
    series_spans.empty? ? base_spans : merge_spans(base_spans + series_spans)
  end

  def quantity_first_media_spans(source, protected_spans = [], pattern: QUANTITY_FIRST_MEDIA_LABEL)
    return [] unless pattern.match?(source)

    gap_spans = gap_mask_spans_with_recorded_series(source, protected_spans)
    spans = []
    span_index = 0
    cursor = 0
    source.scan(pattern) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      if match.names.include?("comma_whole") && match[:comma_whole]
        normalized_whole = TitleKey.normalize_decimal_digits(match[:comma_whole])
        if normalized_whole.length > 1 && normalized_whole.start_with?("0")
          cursor = span_end
          next
        end
      end
      span = span_start...span_end
      span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
      overlaps = span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])
      is_explicit_media_qty = pattern == QUANTITY_FIRST_MEDIA_LABEL
      preceded_by_unit = if span_start > cursor
        gap = mask_spans_in_slice(source.byteslice(cursor...span_start), gap_spans, offset: cursor)
        dangling_split_unit_before_token?(gap, year_token: false, allow_closed_media_unit: is_explicit_media_qty)
      else
        false
      end
      invalid_tail = if is_explicit_media_qty
        tail = ratio_continuation_window(source, span_end, protected_spans, limit: 96)
        qty_count = TitleKey.normalize_decimal_digits(match[:count]).to_i
        qty_family = ratio_unit_family(match[:unit])
        prev_codec = preceding_codec_context?(source, span_start, protected_spans)
        track_count_tail_has_invalid_number?(tail, check_adjacent: true, unit_family: qty_family, initial_count: qty_count, initial_prev_codec: prev_codec)
      else
        false
      end
      spans << span unless overlaps || preceded_by_unit || invalid_tail
      cursor = span_end
    end
    merge_spans(spans)
  end

  def mask_spans_preserving_bytes(source, sorted_spans)
    return source if sorted_spans.empty?

    masked = +""
    cursor = 0
    sorted_spans.each do |span|
      masked << source.byteslice(cursor...span.begin) if span.begin > cursor
      masked << (" " * (span.end - span.begin))
      cursor = span.end
    end
    masked << source.byteslice(cursor..) if cursor < source.bytesize
    masked
  end

  def usenet_closing_quote_metadata_suffix?(suffix, raw_title: suffix)
    stripped = suffix.to_s.strip
    return true if stripped.empty? || stripped.match?(USENET_YENC_SUFFIX)

    explicitly_abridged = explicitly_abridged_release?(raw_title) || explicitly_abridged_release?(stripped)
    before_raw_narrator = raw_title
    raw_without_narrator = strip_bracketed_narrator_credits(raw_title, legacy: explicitly_abridged)
    explicit_narrator_stripped = raw_without_narrator != before_raw_narrator
    cleaned = strip_bracketed_narrator_credits(stripped, legacy: explicitly_abridged)
    explicit_narrator_stripped ||= cleaned != stripped
    unless explicitly_abridged
      cleaned, bracketed_illustrator_vetoed = strip_bracketed_illustrator_credits(cleaned)
      return false if bracketed_illustrator_vetoed

      cleaned, unbracketed_illustrator_vetoed = strip_unbracketed_illustrator_credits(cleaned)
      return false if unbracketed_illustrator_vetoed
    end
    cleaned = strip_standalone_audiobook_one_file_count(cleaned)
    cleaned = strip_bracketed_publication_years(cleaned)
    cleaned = strip_matches_outside_spans(cleaned, BRACKETED_ARCHIVE_TAG)
    allow_bare_narrator = (@parsed[:format] == :audiobook || @book.audiobook?) &&
      !explicit_narrator_stripped &&
      !explicitly_abridged &&
      corroborated_narrator_names.any?
    wrapper_stripped = false
    wrapper_vetoed = false
    wrapper_usenet = false
    unless explicitly_abridged
      cleaned = gsub_outside_spans(cleaned, BITRATE_KBS_UNIT) { |m| "#{m[:rate]}#{m[:sep]}kbps" }
      cleaned = normalize_vbr_bitrate_ranges(cleaned)
      cleaned, wrapper_stripped, wrapper_vetoed, wrapper_usenet = strip_trailing_wrappers(" #{cleaned}", allow_bare_narrator_trailer: allow_bare_narrator, raw_source: stripped)
    end
    cleaned = strip_matches_outside_spans(cleaned, TRAILING_ZIP_EXTENSION)
    usenet_context = wrapper_usenet || usenet_release?
    cleaned, scene_group_vetoed = strip_trailing_scene_group(
      " #{cleaned}",
      allow_bracketed_trailer: !explicitly_abridged && wrapper_stripped,
      allow_bare_narrator_trailer: allow_bare_narrator,
      usenet_wrapped: usenet_context
    )
    return false if wrapper_vetoed || scene_group_vetoed ||
      (usenet_context && unprotected_chaptered_token?(stripped)) ||
      vetoed_trailing_scene_group?(cleaned, usenet_wrapped: usenet_context)

    cleaned = gsub_outside_spans(cleaned, SPACED_BITRATE) { |m| "#{TitleKey.normalize_decimal_digits(m[:rate])}kbps" }

    cleaned = strip_bracketed_hex_hashes(cleaned)
    cleaned = strip_shared_metadata_tags(cleaned, strip_hashes: true)
    if allow_bare_narrator && BARE_BRACKETED_NARRATOR_TAG.match?(cleaned)
      stripped_bare = false
      last_pos = 0
      gap_clean = true
      cleaned = cleaned.gsub(BARE_BRACKETED_NARRATOR_TAG) do
        match = Regexp.last_match
        next match[0] if stripped_bare || !gap_clean

        tag_start, tag_end = match.byteoffset(0)
        if tag_start > last_pos
          gap_clean = bare_narrator_gap_clean?(cleaned.byteslice(last_pos...tag_start))
          last_pos = tag_start
        end
        if gap_clean && plausible_bare_narrator_name?(match[:names])
          stripped_bare = true
          stripped_bracket_replacement(cleaned, tag_start, tag_end)
        else
          match[0]
        end
      end
    end
    phrase_forms = TitleKey.new(SequenceMarker.neutralize(cleaned)).phrase_forms
    return true if phrase_forms.empty?

    non_title_phrases = (author_phrase_lists + series_phrase_lists + supplemental_metadata_phrase_lists).reject(&:empty?).uniq.sort_by { |p| -p.length }
    phrase_forms.any? do |form|
      tokens = form.tokens
      covered = covered_token_positions(form, non_title_phrases)
      tokens.each_with_index.all? do |token, index|
        covered[index] || ignorable_release_token?(token)
      end
    end
  end

  def strip_bracketed_publication_years(source)
    cleaned = strip_bracketed_dates(source)
    return cleaned unless BRACKETED_PUBLICATION_YEAR.match?(cleaned)

    sorted_spans = merge_spans(protected_title_spans(cleaned))
    gap_spans = gap_mask_spans_with_recorded_series(cleaned, sorted_spans)
    span_index = 0
    cursor = 0
    cleaned.gsub(BRACKETED_PUBLICATION_YEAR) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      preceded_by_unit = if span_start > cursor
        gap = mask_spans_in_slice(cleaned.byteslice(cursor...span_start), gap_spans, offset: cursor)
        dangling_split_unit_before_token?(gap, year_token: true, allow_unbracketed_source_year: false)
      else
        false
      end
      cursor = span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      overlaps = span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
      if overlaps || preceded_by_unit || !TitleKey.normalize_decimal_digits(match[:digits]).match?(PUBLICATION_YEAR_TOKEN)
        match[0]
      else
        stripped_bracket_replacement(cleaned, span_start, span_end)
      end
    end
  end

  def stripped_bracket_replacement(source, span_start, span_end)
    return " " if span_end <= span_start

    first_b = source.getbyte(span_start)
    last_b = source.getbyte(span_end - 1)
    bracketed = (first_b == 40 || first_b == 91) && (last_b == 41 || last_b == 93)
    bracketed && adjacent_to_list_separator?(source, span_start, span_end) ? "[ ]" : " "
  end

  def adjacent_to_list_separator?(source, span_start, span_end)
    pos = span_start
    while pos > 0
      b = source.getbyte(pos - 1)
      if b == 44 || b == 59
        return true
      elsif b == 32 || (b >= 9 && b <= 13) || b == 45 || b == 46 || b == 95
        pos -= 1
      elsif b >= 0x80
        char_start = pos - 1
        char_start -= 1 while char_start > 0 && (source.getbyte(char_start) & 0xC0) == 0x80
        break unless source.byteslice(char_start...pos).match?(/\A[\s\u2010-\u2015\u2212]\z/)

        pos = char_start
      else
        break
      end
    end

    pos = span_end
    len = source.bytesize
    while pos < len
      b = source.getbyte(pos)
      if b == 44 || b == 59
        return true
      elsif b == 32 || (b >= 9 && b <= 13) || b == 45 || b == 46 || b == 95
        pos += 1
      elsif b >= 0x80
        char_end = pos + 1
        char_end += 1 while char_end < len && (source.getbyte(char_end) & 0xC0) == 0x80
        break unless source.byteslice(pos...char_end).match?(/\A[\s\u2010-\u2015\u2212]\z/)

        pos = char_end
      else
        break
      end
    end
    false
  end

  def strip_bracketed_dates(source)
    return source unless BRACKETED_DATE_SPAN.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    gap_spans = gap_mask_spans_with_recorded_series(source, sorted_spans)
    span_index = 0
    cursor = 0
    source.gsub(BRACKETED_DATE_SPAN) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      preserve_source_year = false
      preceded_by_unit = if span_start > cursor
        gap = mask_spans_in_slice(source.byteslice(cursor...span_start), gap_spans, offset: cursor)
        strict_dangling = dangling_split_unit_before_token?(gap, year_token: true, allow_unbracketed_source_year: false)
        if strict_dangling && !dangling_split_unit_before_token?(gap, year_token: true)
          preserve_source_year = true
          false
        else
          strict_dangling
        end
      else
        false
      end
      cursor = span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      overlaps = span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
      if overlaps || preceded_by_unit || !valid_bracketed_date_match?(match)
        match[0]
      elsif preserve_source_year
        year_str = TitleKey.normalize_decimal_digits(match[:y1] || match[:y2] || match[:y3])
        "#{match[0][0]}#{year_str}#{match[0][-1]}"
      else
        stripped_bracket_replacement(source, span_start, span_end)
      end
    end
  end

  def valid_bracketed_date_match?(match)
    if match[:y1]
      year_str = TitleKey.normalize_decimal_digits(match[:y1])
      return false unless year_str.match?(PUBLICATION_YEAR_TOKEN)

      month = TitleKey.normalize_decimal_digits(match[:m1]).to_i
      return month.between?(1, 12) unless match[:d1]

      day = TitleKey.normalize_decimal_digits(match[:d1]).to_i
      Date.valid_date?(year_str.to_i, month, day)
    elsif match[:y2]
      year_str = TitleKey.normalize_decimal_digits(match[:y2])
      return false unless year_str.match?(PUBLICATION_YEAR_TOKEN)

      a = TitleKey.normalize_decimal_digits(match[:a2]).to_i
      b = TitleKey.normalize_decimal_digits(match[:b2]).to_i
      Date.valid_date?(year_str.to_i, a, b) || Date.valid_date?(year_str.to_i, b, a)
    elsif match[:y3]
      year_str = TitleKey.normalize_decimal_digits(match[:y3])
      return false unless year_str.match?(PUBLICATION_YEAR_TOKEN)

      TitleKey.normalize_decimal_digits(match[:m3]).to_i.between?(1, 12)
    else
      false
    end
  end

  def exposed_post_title_number_status(source, raw_title: nil, extra_observed_positions: [])
    neutralized = neutralize_for_position_check(source)
    title_spans = merge_spans(protected_title_spans(neutralized))
    first_title_span = title_spans.first
    return nil unless first_title_span

    series_span_phrases = recorded_series_span_phrases
    active_series_spans = []
    if series_span_phrases.any?
      series_spans = merge_spans(phrase_spans_for_phrases(neutralized, series_span_phrases))
      active_series_spans = series_spans.reject { |s| spans_overlap?(s, first_title_span) }
      return nil if active_series_spans.any? && recorded_series_position_tuple.present?
    end

    has_conflict = false
    if active_series_spans.any? && raw_title
      raw_checked = without_audiobook_file_count(unwrap_non_year_four_digit_brackets(raw_title))
      has_conflict = true if non_adjacent_series_number_conflict?(raw_checked, series_span_phrases)
    end

    extra_exempt_spans = extra_exempt_span_phrases.any? ? phrase_spans_for_phrases(neutralized, extra_exempt_span_phrases) : []
    usenet_span = usenet_subject_file_index_span(neutralized, raw_title || neutralized)
    pre_title_exempt = pre_title_date_and_isbn_spans(neutralized, first_title_span.begin)
    pre_title_exempt << usenet_span if usenet_span
    exempt_spans = merge_spans(title_spans + active_series_spans + extra_exempt_spans + pre_title_exempt)
    return :hard_conflict if signed_negative_outside_spans?(neutralized, exempt_spans, after: first_title_span.end)

    all_numbers = extract_segment_numbers(neutralized)
    last_vbr_pos = last_vbr_byte_offset(neutralized)
    non_exempt_numbers = filter_non_series_numbers(all_numbers, exempt_spans, source: neutralized, last_vbr_pos: last_vbr_pos)
    return has_conflict ? :conflict : nil if non_exempt_numbers.empty?

    non_exempt_indices = non_exempt_numbers.each_with_object(Set.new) { |entry, set| set << entry[:index] }
    inline_offsets = active_series_spans.any? ? inline_series_number_offsets(neutralized, active_series_spans) : EMPTY_SET
    adjacent_offsets = active_series_spans.any? ? adjacent_series_position_offsets(neutralized, active_series_spans) : EMPTY_SET
    series_position_ends = series_position_end_offsets(non_exempt_numbers, adjacent_offsets)
    pre_title_count = 0
    seen_bare_bitrate = false
    expected_series_position = recorded_series_position_tuple || extra_observed_positions.first
    accepted_quantity_indices = Set.new
    non_exempt_numbers.each do |entry|
      if non_series_quantity_number?(neutralized, entry, all_entries: all_numbers, non_exempt_indices: non_exempt_indices, accepted_quantity_indices: accepted_quantity_indices, series_position_ends: series_position_ends, inline_series_offsets: inline_offsets, protected_spans: exempt_spans)
        accepted_quantity_indices << entry[:index]
        if entry[:frac].nil? &&
            ((BARE_AUDIO_BITRATES.include?(entry[:whole]) && !entry_followed_by_media_unit?(neutralized, entry, all_numbers)) ||
              entry_followed_by_bitrate_range?(neutralized, entry, all_numbers))
          return :hard_conflict if seen_bare_bitrate

          seen_bare_bitrate = true
        end
        next
      end
      return :hard_conflict if entry[:span].begin >= first_title_span.end &&
        strict_bitrate_range_start?(neutralized, entry, allow_spaced_dash: !adjacent_offsets.include?(entry[:match_start]), last_vbr_pos: last_vbr_pos)
      next if adjacent_offsets.include?(entry[:match_start])

      if entry[:span].begin < first_title_span.end
        return :hard_conflict if expected_series_position && !entry_matches_series_position?(entry, expected_series_position)

        pre_title_count += entry[:frac].present? ? 2 : 1
        has_conflict = true if pre_title_count >= 2
      else
        return :hard_conflict if entry[:negative]

        prev_end = entry[:index].positive? ? all_numbers[entry[:index] - 1][:span].end : first_title_span.end
        head_start = [ prev_end, first_title_span.end ].max
        head = neutralized.byteslice(head_start...entry[:span].begin).to_s
        head_to_match = entry[:match_start] >= head_start ? neutralized.byteslice(head_start...entry[:match_start]).to_s : head
        next_start = all_numbers[entry[:index] + 1]&.dig(:span)&.begin || neutralized.bytesize
        tail = neutralized.byteslice(entry[:span].end...next_start).to_s
        return :hard_conflict if head.match?(LEADING_CONTINUATION_SEPARATOR) || head.match?(/[&+|~→×\u2715\u2716\u2A2F\u2795][^\(\[\)\]]*\z/)
        return :hard_conflict if tail.match?(TRAILING_CONTINUATION_SEPARATOR) || tail.match?(/\A[^\(\[\)\]]*[&+|~→×\u2715\u2716\u2A2F\u2795]/)
        return :hard_conflict if head.match?(CROSS_BRACKET_LIST_SEPARATOR)
        return :hard_conflict if tail.match?(TRAILING_CROSS_BRACKET_LIST_SEPARATOR)
        return :hard_conflict if head.match?(LEADING_FORBIDDEN_POSITION_SEPARATOR) || head_to_match.match?(LEADING_FORBIDDEN_POSITION_SEPARATOR)
        return :hard_conflict if tail.match?(INTRA_BRACKET_TRAILING_FORBIDDEN_SEP)
        return :hard_conflict if entry_followed_by_bitrate_range?(neutralized, entry, all_numbers)

        has_conflict = true
      end
    end
    has_conflict ? :conflict : nil
  end

  def entry_matches_series_position?(entry, expected_pos)
    return false if expected_pos == UNPARSEABLE_SERIES_POSITION

    frac = entry[:frac]&.sub(/0+\z/, "")
    candidate = if entry[:negative]
      [ :negative, entry[:whole].to_i, frac.to_s ]
    elsif frac.present?
      [ entry[:whole].to_i, frac ]
    else
      [ entry[:whole].to_i ]
    end
    candidate == expected_pos
  end

  def signed_negative_outside_spans?(source, exempt_spans, after: 0)
    return false unless SIGNED_NEGATIVE_NUMBER.match?(source)

    span_index = 0
    found = false
    source.scan(SIGNED_NEGATIVE_NUMBER) do
      span_start, span_end = Regexp.last_match.byteoffset(0)
      next if span_end <= after

      span = span_start...span_end
      span_index += 1 while span_index < exempt_spans.length && exempt_spans[span_index].end <= span.begin
      next if span_index < exempt_spans.length && spans_overlap?(span, exempt_spans[span_index])

      found = true
      break
    end
    found
  end

  def pre_title_date_and_isbn_spans(source, limit)
    return [] if limit <= 0

    prefix = source.byteslice(0...limit)
    spans = []
    if BRACKETED_DATE_SPAN.match?(prefix)
      prefix.scan(BRACKETED_DATE_SPAN) do
        match = Regexp.last_match
        next unless valid_bracketed_date_match?(match)

        span_start, span_end = match.byteoffset(0)
        spans << (span_start...span_end)
      end
    end
    if BRACKETED_HYPHENATED_ISBN.match?(prefix)
      prefix.scan(BRACKETED_HYPHENATED_ISBN) do
        match = Regexp.last_match
        next unless valid_isbn_digits?(TitleKey.normalize_decimal_digits(match[0]).gsub(/[^0-9Xx]/, ""))

        span_start, span_end = match.byteoffset(0)
        spans << (span_start...span_end)
      end
    end
    spans
  end

  def non_adjacent_series_number_conflict?(source, series_span_phrases)
    neutralized = neutralize_for_position_check(source)
    title_spans = merge_spans(protected_title_spans(neutralized))
    first_title_span = title_spans.first
    return false unless first_title_span

    series_spans = merge_spans(phrase_spans_for_phrases(neutralized, series_span_phrases))
    active_series_spans = series_spans.reject { |s| spans_overlap?(s, first_title_span) }
    return false if active_series_spans.empty?

    extra_exempt_spans = extra_exempt_span_phrases.any? ? phrase_spans_for_phrases(neutralized, extra_exempt_span_phrases) : []
    exempt_spans = merge_spans(title_spans + active_series_spans + extra_exempt_spans)
    all_numbers = extract_segment_numbers(neutralized)
    non_exempt_numbers = filter_non_series_numbers(all_numbers, exempt_spans, source: neutralized)
    return false if non_exempt_numbers.empty?

    non_exempt_indices = non_exempt_numbers.each_with_object(Set.new) { |entry, set| set << entry[:index] }
    inline_offsets = inline_series_number_offsets(neutralized, active_series_spans)
    adjacent_offsets = adjacent_series_position_offsets(neutralized, active_series_spans)
    series_position_ends = series_position_end_offsets(non_exempt_numbers, adjacent_offsets)
    non_exempt_numbers.any? do |entry|
      next false if entry[:span].begin < first_title_span.end
      next false if non_series_quantity_number?(neutralized, entry, all_entries: all_numbers, non_exempt_indices: non_exempt_indices, series_position_ends: series_position_ends, inline_series_offsets: inline_offsets, protected_spans: exempt_spans)
      next false if adjacent_offsets.include?(entry[:match_start])

      true
    end
  end

  def adjacent_series_position_offsets(neutralized, active_series_spans)
    scanner = StringScanner.new(neutralized)
    offsets = Set.new
    active_series_spans.each do |span|
      next if span.end >= neutralized.bytesize

      scanner.pos = span.end
      scanner.skip(SERIES_POSITION_SEPARATOR)
      offsets << scanner.pos
    end
    offsets
  end

  def normalize_raw_release_title(text)
    text.to_s.scrub.gsub(/(\p{L})[\u00B4\u1FEF](\p{L})/, "\\1'\\2").unicode_normalize(:nfkc)
  end

  def cleaned_release_title_for_extra_words(raw_title = normalize_raw_release_title(@search_result.title), explicitly_abridged: nil, allow_legacy_narrator_words: false)
    explicitly_abridged = explicitly_abridged_release?(raw_title) if explicitly_abridged.nil?
    before_raw_narrator = raw_title
    raw_title = strip_bracketed_narrator_credits(raw_title, legacy: explicitly_abridged, allow_legacy_narrator_words: allow_legacy_narrator_words)
    explicit_narrator_stripped = raw_title != before_raw_narrator
    illustrator_vetoed = false
    unless explicitly_abridged
      raw_title, bracketed_illustrator_vetoed = strip_bracketed_illustrator_credits(raw_title)
      raw_title, unbracketed_illustrator_vetoed = strip_unbracketed_illustrator_credits(raw_title)
      illustrator_vetoed = bracketed_illustrator_vetoed || unbracketed_illustrator_vetoed
    end

    cleaned = strip_author_credit(
      raw_title,
      author: @book.author,
      protected_title: @book.title
    )
    ratio_vetoed = (@parsed[:format] == :audiobook || @book.audiobook?) &&
      (contradictory_complete_ratio?(cleaned) ||
        conflicting_audiobook_media_counts?(cleaned) ||
        contradictory_audiobook_media_tail?(cleaned))
    cleaned = strip_standalone_audiobook_one_file_count(cleaned)
    cleaned = strip_bracketed_publication_years(cleaned)
    cleaned = strip_matches_outside_spans(cleaned, BRACKETED_ARCHIVE_TAG)
    before_narrator = cleaned
    cleaned = strip_bracketed_narrator_credits(cleaned, legacy: explicitly_abridged, allow_legacy_narrator_words: allow_legacy_narrator_words)
    explicit_narrator_stripped ||= cleaned != before_narrator
    unless explicitly_abridged
      cleaned, second_illustrator_vetoed = strip_bracketed_illustrator_credits(cleaned)
      illustrator_vetoed ||= second_illustrator_vetoed
    end
    explicitly_abridged ||= explicitly_abridged_release?(cleaned)
    allow_bare_narrator_trailer = (@parsed[:format] == :audiobook || @book.audiobook?) &&
      !explicit_narrator_stripped &&
      !explicitly_abridged &&
      corroborated_narrator_names.any?
    wrapper_stripped = false
    wrapper_vetoed = false
    wrapper_usenet = false
    unless explicitly_abridged
      cleaned = gsub_outside_spans(cleaned, BITRATE_KBS_UNIT) { |m| "#{m[:rate]}#{m[:sep]}kbps" }
      cleaned = normalize_vbr_bitrate_ranges(cleaned)
      cleaned, wrapper_stripped, wrapper_vetoed, wrapper_usenet = strip_trailing_wrappers(cleaned, allow_bare_narrator_trailer: allow_bare_narrator_trailer, raw_source: raw_title)
    end
    cleaned = strip_matches_outside_spans(cleaned, TRAILING_ZIP_EXTENSION)
    usenet_context = wrapper_usenet || usenet_release?
    wrapper_vetoed ||= usenet_context && unprotected_chaptered_token?(raw_title)
    cleaned, scene_group_vetoed = strip_trailing_scene_group(
      cleaned,
      allow_bracketed_trailer: !explicitly_abridged && wrapper_stripped,
      allow_bare_narrator_trailer: allow_bare_narrator_trailer,
      usenet_wrapped: usenet_context
    )
    cleaned = gsub_outside_spans(cleaned, SPACED_BITRATE) { |m| "#{TitleKey.normalize_decimal_digits(m[:rate])}kbps" }
    if explicitly_abridged
      cleaned = strip_legacy_metadata_tags(cleaned)
    else
      cleaned = strip_bracketed_hex_hashes(cleaned)
      cleaned = strip_shared_metadata_tags(cleaned, strip_hashes: true)
    end
    if (@parsed[:format] == :audiobook || @book.audiobook?) &&
        !explicit_narrator_stripped &&
        !explicitly_abridged &&
        corroborated_narrator_names.any?
      cleaned = strip_bare_audiobook_narrator_tag(cleaned)
    end
    cleaned = normalize_recorded_series_roman_one(cleaned)
    [ cleaned, scene_group_vetoed || ratio_vetoed || wrapper_vetoed || illustrator_vetoed, usenet_context ]
  end

  def normalize_vbr_bitrate_ranges(source)
    return source unless audiobook_bitrate_range_allowed? && source.match?(/kb(?:ps|\/s)/i) && VBR_BITRATE_RANGE.match?(source)

    title_spans = merge_spans(protected_title_spans(source))
    series_offsets = if @book.series.present?
      first_title = title_spans.first
      series_spans = merge_spans(phrase_spans_for_phrases(source, recorded_series_span_phrases))
      active_series_spans = first_title ? series_spans.reject { |s| spans_overlap?(s, first_title) } : series_spans
      active_series_spans.any? ? adjacent_series_position_offsets(source, active_series_spans) : EMPTY_SET
    else
      EMPTY_SET
    end

    gsub_outside_spans(source, VBR_BITRATE_RANGE) do |match|
      lower = TitleKey.normalize_decimal_digits(match[:lower]).to_i
      upper = TitleKey.normalize_decimal_digits(match[:upper]).to_i
      if valid_bitrate_range?(lower, upper)
        span_start, _span_end = match.byteoffset(0)
        win_start = [ span_start - 32, 0 ].max
        win_start += 1 while win_start < span_start && (source.getbyte(win_start) & 0xC0) == 0x80
        before_win = mask_spans_in_slice(source.byteslice(win_start...span_start), title_spans, offset: win_start)
        next match[0] if series_offsets.include?(span_start) || before_win.match?(BITRATE_SEQUENCE_PRECEDER)

        "#{lower}-#{upper}kbps"
      else
        match[0]
      end
    end
  end

  def normalize_split_unabridged_outside_title(source)
    gsub_outside_spans(source, UNABRIDGED_SPLIT_PREFIX) { "un" }
  end

  def explicitly_abridged_release?(source)
    normalized = normalize_split_unabridged_outside_title(source)
    if ABRIDGED_MARKER.match?(normalized)
      sorted_spans = merge_spans(protected_title_spans(normalized))
      span_index = 0
      found = false
      normalized.scan(ABRIDGED_MARKER) do
        span_start, span_end = Regexp.last_match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
        next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])

        found = true
        break
      end
      return true if found
    end

    TitleKey.new(normalized).phrase_forms.any? do |form|
      tokens = form.tokens
      next false unless tokens.include?("abridged") || tokens.include?("abr")

      covered = covered_token_positions(form, title_phrase_lists)
      tokens.each_with_index.any? do |token, index|
        !covered[index] && (token == "abridged" || token == "abr")
      end
    end
  end

  def strip_legacy_metadata_tags(source)
    cleaned = source
    if @parsed[:format] == :audiobook || @book.audiobook?
      cleaned = strip_standalone_file_structure_tags(cleaned, SINGLE_FILE_STRUCTURE_TAG, replacement: " chaptered ", reject_range_preceder: true, range_replacement: "1 file", allow_closed_media_unit: true, validate_file_tail: true)
      cleaned = strip_matches_outside_spans(cleaned, MULTI_FILE_STRUCTURE_TAG)
    end
    ReleaseParserService::MULTI_LANGUAGE_PATTERNS.each do |pattern|
      cleaned = strip_matches_outside_spans(cleaned, pattern, metadata: true)
    end
    cleaned
  end

  def strip_audiobook_extended_metadata_tags(source)
    return source unless @parsed[:format] == :audiobook || @book.audiobook?

    cleaned = source
    unless multiple_unprotected_clocks?(cleaned)
      cleaned = strip_standalone_file_structure_tags(
        cleaned,
        AUDIOBOOK_CLOCK_DURATION_TAG,
        replacement: ->(m) { m[0].start_with?("(", "[") ? " " : " chaptered " },
        allow_closed_media_unit: true
      )
    end
    cleaned = strip_standalone_file_structure_tags(cleaned, BRACKETED_RATIO_TAG, allow_closed_media_unit: true) do |src, span_start, span_end, match, sorted_spans|
      matching_brackets = matching_ratio_brackets?(match)
      count = complete_ratio_match_count(match)
      initial_unit = complete_ratio_unit_family(match)
      after_ratio = ratio_continuation_window(src, span_end, sorted_spans)
      prev_codec = preceding_codec_context?(src, span_start, sorted_spans)
      matching_brackets && count && !contradictory_ratio_continuation?(after_ratio, closed_ratio: true, initial_unit: initial_unit, initial_count: count, initial_prev_codec: prev_codec)
    end
    cleaned = strip_standalone_file_structure_tags(cleaned, UNBRACKETED_MEDIA_RATIO_TAG) do |src, span_start, span_end, match, sorted_spans|
      count = complete_ratio_match_count(match)
      initial_unit = complete_ratio_unit_family(match)
      after_ratio = ratio_continuation_window(src, span_end, sorted_spans)
      prev_codec = preceding_codec_context?(src, span_start, sorted_spans)
      count && !contradictory_ratio_continuation?(after_ratio, initial_unit: initial_unit, initial_count: count, initial_prev_codec: prev_codec)
    end
    strip_consistent_audiobook_track_counts(cleaned)
  end

  def strip_consistent_audiobook_track_counts(source)
    return source unless AUDIOBOOK_TRACK_COUNT_TAG.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    gap_spans = gap_mask_spans_with_recorded_series(source, sorted_spans)
    matches = []
    counts = Set.new
    span_index = 0
    cursor = 0
    source.scan(AUDIOBOOK_TRACK_COUNT_TAG) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      if preceded_by_decimal_prefix?(source, span_start) || preceded_by_negative_sign?(source, span_start)
        cursor = span_end
        next
      end
      preceded_by_unit = false
      preceded_by_range = false
      if span_start > cursor
        raw_gap = source.byteslice(cursor...span_start)
        gap = mask_spans_in_slice(raw_gap, gap_spans, offset: cursor)
        preceded_by_unit = dangling_split_unit_before_token?(gap, year_token: false, allow_closed_media_unit: true)
        range_gap = mask_spans_in_slice(raw_gap, sorted_spans, offset: cursor)
        if (range_match = range_gap.match(NUMBER_RANGE_OR_LIST_BEFORE_TAG))
          raw_num = range_match[:num_b] || range_match[:num]
          preceded_by_range = raw_num.nil? || !TitleKey.normalize_decimal_digits(raw_num).match?(PUBLICATION_YEAR_TOKEN)
        end
      end
      cursor = span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])

      count = TitleKey.normalize_decimal_digits(match[:count]).to_i
      unit_down = match[:unit].downcase
      next if unit_down == "track" && count != 1
      next if preceded_by_unit || preceded_by_range

      tail = ratio_continuation_window(source, span_end, sorted_spans, limit: 96)
      prev_codec = preceding_codec_context?(source, span_start, sorted_spans)
      next if track_count_tail_has_invalid_number?(tail, check_adjacent: true, unit_family: :track, initial_count: count, initial_prev_codec: prev_codec)

      counts << count
      return source if counts.size > 1

      matches << span
    end
    return source if matches.empty?

    rebuilt = +""
    out_cursor = 0
    matches.each do |span|
      rebuilt << source.byteslice(out_cursor...span.begin) if span.begin > out_cursor
      rebuilt << " chaptered "
      out_cursor = span.end
    end
    rebuilt << source.byteslice(out_cursor..) if out_cursor < source.bytesize
    rebuilt
  end

  def track_count_tail_has_invalid_number?(tail, check_adjacent: false, unit_family: nil, initial_count: 1, initial_prev_codec: false)
    rest = tail
    seen_codec = initial_prev_codec
    seen_bitrate = false
    noise = ignorable_release_tokens
    12.times do
      return false if rest.empty?

      if (closer_match = rest.match(TRACK_COUNT_TAIL_CLOSER))
        return false unless check_adjacent

        after_close = rest.byteslice(closer_match.byteoffset(0).last..)
        return contradictory_ratio_continuation?(
          after_close,
          closed_ratio: true,
          initial_unit: unit_family,
          initial_count: initial_count,
          initial_bare_bitrate: seen_bitrate,
          initial_prev_codec: seen_codec
        )
      end

      if (clock_match = rest.match(TRACK_COUNT_ATTACHED_CLOCK_TAIL))
        seen_codec = false
        rest = rest.byteslice(clock_match.byteoffset(0).last..)
        next
      end

      if (match = rest.match(TRACK_COUNT_ATTACHED_NUMBER_TAIL))
        seen_codec = false if match[0].match?(PRECEDING_CODEC_RESET_SEP)
        num = TitleKey.normalize_decimal_digits(match[:num])
        after_num = rest.byteslice(match.byteoffset(0).last..)
        if (unit_match = after_num.match(AUDIO_BITRATE_DURATION_FOLLOWER))
          seen_codec = false
          rest = after_num.byteslice(unit_match.byteoffset(0).last..)
        elsif !(num.length > 1 && num.start_with?("0")) && (comma_match = after_num.match(AUDIO_COMMA_DURATION_FOLLOWER))
          seen_codec = false
          rest = after_num.byteslice(comma_match.byteoffset(0).last..)
        elsif (media_match = after_num.match(FILE_OR_TRACK_UNIT_FOLLOWER))
          seen_codec = false
          rest = after_num.byteslice(media_match.byteoffset(0).last..)
        elsif BARE_AUDIO_BITRATES.include?(num) && (fmt_match = after_num.match(active_audio_format_follower))
          return true if seen_bitrate

          seen_bitrate = true
          if fmt_match[0].match?(/[\)\]]/)
            rest = after_num
          elsif fmt_match[0].match?(/[\(\[]/)
            return check_adjacent && contradictory_ratio_continuation?(
              after_num,
              closed_ratio: true,
              initial_unit: unit_family,
              initial_count: initial_count,
              initial_bare_bitrate: true,
              initial_prev_codec: false
            )
          else
            seen_codec = true
            rest = after_num.byteslice(fmt_match.byteoffset(0).last..)
          end
        elsif seen_codec && !seen_bitrate && BARE_AUDIO_BITRATES.include?(num)
          seen_bitrate = true
          seen_codec = false
          rest = after_num
        elsif num.match?(PUBLICATION_YEAR_TOKEN)
          seen_codec = false
          if (date_tail = after_num.match(ISO_DATE_TAIL_AFTER_YEAR))
            month = TitleKey.normalize_decimal_digits(date_tail[:month]).to_i
            day = TitleKey.normalize_decimal_digits(date_tail[:day]).to_i
            return true unless Date.valid_date?(num.to_i, month, day)

            rest = after_num.byteslice(date_tail.byteoffset(0).last..)
          else
            rest = after_num
          end
        else
          return true
        end
        next
      end

      if (bracket_match = rest.match(TRACK_COUNT_ATTACHED_BRACKET_TAIL))
        return true if bracket_match[:roman]

        num = TitleKey.normalize_decimal_digits(bracket_match[:num])
        return true unless num.match?(PUBLICATION_YEAR_TOKEN)

        seen_codec = false
        rest = rest.byteslice(bracket_match.byteoffset(0).last..)
        next
      end

      word_match = rest.match(TRACK_COUNT_ATTACHED_WORD_TAIL)
      unless word_match
        same_bracket_tail = rest.match(SAME_BRACKET_REMAINDER)
        return true if same_bracket_tail && same_bracket_tail[0].match?(/\p{Nd}/)

        return false
      end

      word = word_match[:word].downcase
      return true if word.length == 1 || word.match?(TRACK_COUNT_ROMAN_TOKEN)

      unless noise.include?(word) || RELEASE_STOPWORDS.include?(word)
        same_bracket_tail = rest.match(SAME_BRACKET_REMAINDER)
        return true if same_bracket_tail && same_bracket_tail[0].match?(/\p{Nd}/)

        return false
      end

      seen_codec = false if word_match[0].match?(PRECEDING_CODEC_RESET_SEP)
      seen_codec = true if active_audio_bitrate_context_words.include?(word)
      rest = rest.byteslice(word_match.byteoffset(0).last..)
    end
    true
  end

  def contradictory_audiobook_media_tail?(source)
    return false unless QUANTITY_FIRST_MEDIA_LABEL.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    excluded_spans = sorted_spans.dup
    if INNER_CLOCK_DURATION_TOKEN.match?(source)
      source.scan(INNER_CLOCK_DURATION_TOKEN) do
        s, e = Regexp.last_match.byteoffset(0)
        excluded_spans << (s...e)
      end
    end
    if INLINE_DATE_TOKEN.match?(source)
      source.scan(INLINE_DATE_TOKEN) do
        match = Regexp.last_match
        next unless valid_bracketed_date_match?(match)

        s, e = match.byteoffset(0)
        excluded_spans << (s...e)
      end
    end
    excluded_spans = merge_spans(excluded_spans)
    span_index = 0
    found = false
    terminal_one_file_start = nil
    source.scan(QUANTITY_FIRST_MEDIA_LABEL) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < excluded_spans.length && excluded_spans[span_index].end <= span.begin
      next if span_index < excluded_spans.length && spans_overlap?(span, excluded_spans[span_index])
      next if preceded_by_decimal_prefix?(source, span_start) || preceded_by_negative_sign?(source, span_start)

      count_digits = TitleKey.normalize_decimal_digits(match[:count])
      unit_down = match[:unit].downcase
      next if SINGULAR_DISC_UNIT_WORDS.include?(unit_down) &&
        (count_digits.match?(PUBLICATION_YEAR_TOKEN) || valid_isbn_digits?(count_digits))

      qty_count = count_digits.to_i
      qty_family = ratio_unit_family(unit_down)
      if qty_count == 1 && qty_family == :file
        terminal_one_file_start ||= terminal_one_file_metadata_start(source)
        next if span_end >= terminal_one_file_start
      end
      tail = ratio_continuation_window(source, span_end, sorted_spans, limit: 96)
      prev_codec = preceding_codec_context?(source, span_start, sorted_spans)
      if track_count_tail_has_invalid_number?(tail, check_adjacent: true, unit_family: qty_family, initial_count: qty_count, initial_prev_codec: prev_codec)
        found = true
        break
      end
    end
    found
  end

  def strip_standalone_audiobook_one_file_count(source)
    return source unless @parsed[:format] == :audiobook
    return source unless ReleaseParserService::ONE_FILE_COUNT_PATTERN.match?(source)

    strip_standalone_file_structure_tags(
      source,
      ReleaseParserService::ONE_FILE_COUNT_PATTERN,
      replacement: " chaptered ",
      terminal_space_from: terminal_one_file_metadata_start(source),
      reject_range_preceder: true,
      allow_closed_media_unit: true,
      validate_file_tail: true
    )
  end

  def terminal_one_file_metadata_start(source)
    pos = source.bytesize
    loop do
      pos -= 1 while pos.positive? && [ 32, 9, 10, 13, 11, 12, 34, 39 ].include?(source.getbyte(pos - 1))
      break if pos.zero?

      last_byte = source.getbyte(pos - 1)
      if last_byte == 41 || last_byte == 93
        opener = last_byte == 41 ? 40 : 91
        scan = pos - 2
        scan -= 1 while scan >= 0 && source.getbyte(scan) != opener
        break if scan < 0 || source.getbyte(scan) != opener

        token = source.byteslice(scan...pos)
        break unless token.valid_encoding? && (m = token.match(TERMINAL_ONE_FILE_BRACKETED_TAG))
        break if m[:digits] && !TitleKey.normalize_decimal_digits(m[:digits]).match?(PUBLICATION_YEAR_TOKEN)

        pos = scan
      elsif (last_byte == 115 || last_byte == 83) && pos >= 5 &&
          (source.getbyte(pos - 2) == 112 || source.getbyte(pos - 2) == 80) &&
          (source.getbyte(pos - 3) == 98 || source.getbyte(pos - 3) == 66) &&
          (source.getbyte(pos - 4) == 107 || source.getbyte(pos - 4) == 75)
        scan = pos - 4
        scan -= 1 while scan.positive? && [ 32, 9, 10, 13, 11, 12 ].include?(source.getbyte(scan - 1))
        digit_count = 0
        while scan.positive?
          b = source.getbyte(scan - 1)
          if b.between?(48, 57)
            digit_count += 1
            scan -= 1
            break if digit_count > 4
          elsif b >= 0x80
            ch_start = scan - 1
            ch_start -= 1 while ch_start.positive? && (source.getbyte(ch_start) & 0xC0) == 0x80
            ch = source.byteslice(ch_start...scan)
            break unless ch.valid_encoding? && ch.match?(/\A\p{Nd}\z/)

            digit_count += 1
            scan = ch_start
            break if digit_count > 4
          else
            break
          end
        end
        break unless digit_count.between?(2, 4)

        if scan.positive?
          prev_start = scan - 1
          prev_start -= 1 while prev_start.positive? && (source.getbyte(prev_start) & 0xC0) == 0x80
          prev_char = source.byteslice(prev_start...scan)
          break if prev_char.valid_encoding? && prev_char.match?(/[[:alnum:]]/)
        end

        pos = scan
      else
        break
      end
    end
    pos
  end

  def multiple_unprotected_clocks?(source, sorted_spans = nil)
    return false unless AUDIOBOOK_CLOCK_DURATION_TAG.match?(source)

    sorted_spans ||= merge_spans(protected_title_spans(source))
    span_index = 0
    count = 0
    source.scan(AUDIOBOOK_CLOCK_DURATION_TAG) do
      span_start, span_end = Regexp.last_match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      next if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])

      count += 1
      return true if count > 1
    end
    false
  end

  def strip_standalone_file_structure_tags(source, pattern, replacement: " ", terminal_space_from: nil, allow_closed_media_unit: false, validate_file_tail: false, reject_range_preceder: false, range_replacement: nil)
    return source unless pattern.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    gap_spans = gap_mask_spans_with_recorded_series(source, sorted_spans)
    span_index = 0
    cursor = 0
    source.gsub(pattern) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      if preceded_by_negative_sign?(source, span_start)
        cursor = span_end
        next match[0]
      end
      preceded_by_unit = false
      preceded_by_range = false
      if span_start > cursor
        gap = mask_spans_in_slice(source.byteslice(cursor...span_start), gap_spans, offset: cursor)
        preceded_by_unit = dangling_split_unit_before_token?(gap, year_token: false, allow_closed_media_unit: allow_closed_media_unit)
        if reject_range_preceder && (range_match = gap.match(NUMBER_RANGE_OR_LIST_BEFORE_TAG))
          raw_num = range_match[:num_b] || range_match[:num]
          preceded_by_range = raw_num.nil? || !TitleKey.normalize_decimal_digits(raw_num).match?(PUBLICATION_YEAR_TOKEN)
        end
      end
      cursor = span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      overlaps = span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
      invalid_tail = if validate_file_tail && !(terminal_space_from && span_end >= terminal_space_from)
        tail = ratio_continuation_window(source, span_end, sorted_spans, limit: 96)
        prev_codec = preceding_codec_context?(source, span_start, sorted_spans)
        track_count_tail_has_invalid_number?(tail, check_adjacent: true, unit_family: :file, initial_count: 1, initial_prev_codec: prev_codec)
      else
        false
      end
      if overlaps || preceded_by_unit || invalid_tail || (block_given? && !yield(source, span_start, span_end, match, sorted_spans))
        match[0]
      elsif preceded_by_range
        range_replacement || match[0]
      elsif terminal_space_from && span_end >= terminal_space_from
        stripped_bracket_replacement(source, span_start, span_end)
      elsif replacement.respond_to?(:call)
        res = replacement.call(match)
        res == " " ? stripped_bracket_replacement(source, span_start, span_end) : res
      elsif replacement == " "
        stripped_bracket_replacement(source, span_start, span_end)
      else
        replacement
      end
    end
  end

  def strip_bracketed_isbns(source)
    return source unless BRACKETED_ANY_ISBN.match?(source)

    gsub_outside_spans(source, BRACKETED_ANY_ISBN) do |match|
      normalized = TitleKey.normalize_decimal_digits(match[:isbn]).gsub(/[^0-9Xx]/, "")
      valid_isbn_digits?(normalized) ? stripped_bracket_replacement(source, *match.byteoffset(0)) : match[0]
    end
  end

  def strip_bracketed_vip_tags(source)
    return source unless BRACKETED_VIP_TAG.match?(source)

    gsub_outside_spans(source, BRACKETED_VIP_TAG, metadata: true) do |match|
      span_start, span_end = match.byteoffset(0)
      if bounded_after_slice(source, span_end, 24).match?(VIP_QUALIFIED_NOUN_AFTER)
        match[0]
      else
        stripped_bracket_replacement(source, span_start, span_end)
      end
    end
  end

  def strip_bracketed_ebook_lit_format(source)
    return source unless @book.ebook?
    return source unless EBOOK_LIT_TOKEN.match?(source)

    gsub_outside_spans(source, BRACKETED_EBOOK_LIT_SEGMENT, metadata: true) do |match|
      open = match[:open]
      close = match[:close]
      inner = match[:inner]
      matching_brackets = (open == "[" && close == "]") || (open == "(" && close == ")")
      if matching_brackets && EBOOK_LIT_TOKEN.match?(inner)
        "#{open}#{strip_lit_from_ebook_format_sections(inner)}#{close}"
      else
        match[0]
      end
    end
  end

  def strip_lit_from_ebook_format_sections(inner)
    sections = inner.split(BRACKETED_EBOOK_SECTION_SPLIT, -1)
    down_token_lists = sections.each_with_index.map do |part, idx|
      idx.even? ? part.scan(BRACKETED_EBOOK_WORD_TOKEN).map(&:downcase) : nil
    end
    has_format_companion_section = down_token_lists.any? do |tokens|
      tokens&.any? &&
        tokens.all? { |tok| EBOOK_FORMAT_LIST_TOKENS.include?(tok) } &&
        tokens.any? { |tok| EBOOK_FORMAT_COMPANION_TOKENS.include?(tok) }
    end

    first_non_empty_section_idx = down_token_lists.index { |tokens| tokens&.any? }

    sections.each_with_index.map do |part, idx|
      next part if idx.odd?

      down_tokens = down_token_lists[idx]
      next part unless down_tokens&.include?("lit")

      pure_format_list_with_companion = down_tokens.all? { |tok| EBOOK_FORMAT_LIST_TOKENS.include?(tok) } &&
        down_tokens.any? { |tok| EBOOK_FORMAT_COMPANION_TOKENS.include?(tok) }
      trailing_standalone_lit = first_non_empty_section_idx && idx > first_non_empty_section_idx &&
        has_format_companion_section && STANDALONE_LIT_SECTION.match?(part)

      if pure_format_list_with_companion || trailing_standalone_lit
        part.gsub(EBOOK_LIT_TOKEN, " ")
      else
        part
      end
    end.join
  end

  def strip_pre_series_metadata_tags(source, strip_hashes: true)
    cleaned = strip_hashes ? strip_bracketed_hex_hashes(source) : source
    cleaned = strip_bracketed_isbns(cleaned)
    cleaned = strip_bracketed_vip_tags(cleaned)
    cleaned = strip_bracketed_ebook_lit_format(cleaned)
    cleaned, = strip_unbracketed_illustrator_credits(cleaned)
    cleaned = strip_ordinal_edition_notes(cleaned)
    cleaned = strip_matches_outside_spans(cleaned, BRACKETED_EDITION_NOTE)
    cleaned = strip_legacy_metadata_tags(cleaned)
    strip_audiobook_extended_metadata_tags(cleaned)
  end

  def strip_shared_metadata_tags(source, initial_last_token: nil, strip_hashes: true, prior_series_positions: nil)
    cleaned = strip_pre_series_metadata_tags(source, strip_hashes: strip_hashes)
    cleaned = strip_bracketed_series_tags(cleaned, initial_last_token: initial_last_token, prior_positions: prior_series_positions) if @book.series.blank?
    cleaned
  end

  def gsub_outside_spans(source, pattern, span_capture: 0, metadata: false)
    return source unless pattern.match?(source)

    spans = metadata ? protected_metadata_spans(source) : protected_title_spans(source)
    sorted_spans = merge_spans(spans)
    span_index = 0
    source.gsub(pattern) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(span_capture)
      span = span_start...span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
        match[0]
      else
        yield(match)
      end
    end
  end

  def strip_matches_outside_spans(source, pattern, metadata: false)
    gsub_outside_spans(source, pattern, metadata: metadata) do |match|
      stripped_bracket_replacement(source, *match.byteoffset(0))
    end
  end

  def peel_trailing_suffix(source, sorted_spans, first_title_end)
    cursor = source.bytesize
    gap_end = cursor
    span_idx = sorted_spans.length - 1
    peeled_wrapper = false
    peeled_usenet = false
    audio_ext = nil
    metadata_tags = []
    prev_tag_start = nil
    pending_wrapper_seps = []
    unconfirmed_word_checkpoint = nil
    multiple_clocks = multiple_unprotected_clocks?(source, sorted_spans)
    last_vbr_pos = last_vbr_byte_offset(source)

    while cursor > first_title_end
      win_start = [ cursor - 96, first_title_end ].max
      win_start += 1 while win_start < cursor && (source.getbyte(win_start) & 0xC0) == 0x80
      window = source.byteslice(win_start...cursor)
      trimmed_window = window.sub(WRAPPER_TRAILER_SEPARATORS, "")
      if trimmed_window.empty?
        break if win_start <= first_title_end

        cursor = win_start
        next
      end

      trimmed_cursor = win_start + trimmed_window.bytesize
      last_byte = source.getbyte(trimmed_cursor - 1)
      if last_byte == 41 || last_byte == 93
        open_byte = last_byte == 41 ? 40 : 91
        scan = trimmed_cursor - 2
        scan -= 1 while scan >= first_title_end &&
          source.getbyte(scan) != 40 &&
          source.getbyte(scan) != 91 &&
          source.getbyte(scan) != 41 &&
          source.getbyte(scan) != 93
        break unless scan >= first_title_end && source.getbyte(scan) == open_byte && scan + 1 < trimmed_cursor - 1

        span_start = scan
        span_end = trimmed_cursor
        span_idx -= 1 while span_idx >= 0 && sorted_spans[span_idx].begin >= span_end
        break if span_start < first_title_end || (span_idx >= 0 && spans_overlap?(span_start...span_end, sorted_spans[span_idx]))

        tag = source.byteslice(span_start...span_end)
        break if multiple_clocks && tag.match?(AUDIOBOOK_CLOCK_DURATION_TAG)

        hash_match = tag.match(EXACT_BRACKETED_HEX_HASH)
        if hash_match && bracketed_hex_hash_token?(hash_match[:hash])
          if span_end < gap_end
            wrapper_gap = source.byteslice(span_end...gap_end).tr("\"'“”‘’", " ").gsub(/\s+/, " ")
            if wrapper_gap.match?(CONTINUATION_SYMBOLS_PATTERN) || wrapper_gap.match?(/[,;]/)
              if metadata_tags.any?
                metadata_tags << wrapper_gap
              else
                pending_wrapper_seps << if wrapper_gap.match?(CONTINUATION_SYMBOLS_PATTERN)
                  wrapper_gap
                elsif peeled_wrapper
                  "#{wrapper_gap}[ ]"
                else
                  wrapper_gap
                end
              end
            end
          end
          peeled_wrapper = true
          prev_tag_start = nil
          unconfirmed_word_checkpoint = nil
        else
          gap_text = if prev_tag_start
            raw_gap = source.byteslice(span_end...prev_tag_start).tr("\"'“”‘’", " ").gsub(/\s+/, " ")
            prev_bracketed = source.getbyte(prev_tag_start) == 40 || source.getbyte(prev_tag_start) == 91
            (!prev_bracketed && raw_gap.include?(",") && !raw_gap.include?(";") && !raw_gap.match?(CONTINUATION_SYMBOLS_PATTERN)) ? " " : raw_gap
          elsif metadata_tags.any?
            if span_end < gap_end
              between_gap = source.byteslice(span_end...gap_end).tr("\"'“”‘’", " ").gsub(/\s+/, " ")
              (between_gap.match?(CONTINUATION_SYMBOLS_PATTERN) || between_gap.match?(/[,;]/)) ? between_gap : " "
            else
              " "
            end
          else
            trailing_gap = span_end < gap_end ? source.byteslice(span_end...gap_end).tr("\"'“”‘’", " ").gsub(/\s+/, " ") : ""
            trailing_piece = if trailing_gap.match?(CONTINUATION_SYMBOLS_PATTERN)
              trailing_gap
            elsif trailing_gap.match?(/[,;]/)
              peeled_wrapper ? "#{trailing_gap}[ ]" : trailing_gap
            else
              ""
            end
            pending_piece = pending_wrapper_seps.empty? ? "" : pending_wrapper_seps.reverse.join
            "#{trailing_piece}#{pending_piece}"
          end
          pending_wrapper_seps.clear
          if audio_ext && metadata_tags.any?
            ext_sep = metadata_tags.last.start_with?("[", "(") ? " " : ""
            metadata_tags << "[#{audio_ext}]#{ext_sep}"
          end
          metadata_tags << "#{tag}#{gap_text}"
          prev_tag_start = span_start
          audio_ext = nil
        end
        cursor = span_start
        gap_end = span_start
        next
      end

      match = trimmed_window.match(SINGLE_TRAILING_BOOK_EXTENSION)
      if match && !compatible_trailing_extension?(match[0])
        match = nil
      end
      kind = :ext if match
      unless match
        match = trimmed_window.match(SINGLE_TRAILING_USENET_SUFFIX)
        kind = :usenet if match
      end
      if !match && (meta_match = trimmed_window.match(UNBRACKETED_TRAILER_META_TAIL))
        valid_meta = if meta_match[:range_low]
          low = TitleKey.normalize_decimal_digits(meta_match[:range_low]).to_i
          high = TitleKey.normalize_decimal_digits(meta_match[:range_high]).to_i
          valid_bitrate_range?(low, high)
        elsif meta_match[:meta].match?(PUBLICATION_YEAR_TOKEN)
          m_start, m_end = meta_match.byteoffset(0)
          !strict_bitrate_range_start?(source, { span: (win_start + m_start)...(win_start + m_end), negative: false, frac: nil }, last_vbr_pos: last_vbr_pos)
        else
          true
        end
        if valid_meta
          match = meta_match
          kind = :meta
        end
      end
      if !match && (@parsed[:format] == :audiobook || @book.audiobook?) &&
          (struct_match = trimmed_window.match(UNBRACKETED_AUDIO_STRUCTURE_TAIL))
        unless struct_match[:meta].include?(":") && multiple_clocks
          match = struct_match
          kind = :meta
        end
      end
      if !match && (@parsed[:format] == :audiobook || @book.audiobook?) &&
          (codec_rate_match = trimmed_window.match(UNBRACKETED_CODEC_BITRATE_TAIL))
        raw_rate = codec_rate_match[:rate_a] || codec_rate_match[:rate_b]
        if BARE_AUDIO_BITRATES.include?(TitleKey.normalize_decimal_digits(raw_rate))
          match = codec_rate_match
          kind = :meta
        end
      end
      if !match && (word_match = trimmed_window.match(UNBRACKETED_TRAILER_WORD_TAIL))
        word = word_match[:word]
        if !((peeled_usenet || !(@parsed[:format] == :audiobook || @book.audiobook?)) && word.downcase == "chaptered") &&
            (UNBRACKETED_TRAILER_WORDS.include?(word.downcase) ||
              (UNBRACKETED_CASE_SENSITIVE_TRAILER_WORDS.include?(word) &&
                !(word == "DL" && trimmed_window.match?(/WEB[._]DL\z/))))
          match = word_match
          kind = :word
        end
      end
      break unless match

      match_start_rel, match_end_rel = match.byteoffset(0)
      span_start = win_start + match_start_rel
      span_end = win_start + match_end_rel
      span_idx -= 1 while span_idx >= 0 && sorted_spans[span_idx].begin >= span_end
      break if span_start < first_title_end || (span_idx >= 0 && spans_overlap?(span_start...span_end, sorted_spans[span_idx]))

      if kind == :word || kind == :meta
        unconfirmed_word_checkpoint ||= [ cursor, metadata_tags.length, peeled_wrapper, audio_ext, prev_tag_start, gap_end, pending_wrapper_seps.dup ] unless peeled_wrapper
        gap_text = if prev_tag_start
          source.byteslice(span_end...prev_tag_start).tr("\"'“”‘’", " ").gsub(/\s+/, " ")
        elsif metadata_tags.any?
          if span_end < gap_end
            between_gap = source.byteslice(span_end...gap_end).tr("\"'“”‘’", " ").gsub(/\s+/, " ")
            (between_gap.match?(CONTINUATION_SYMBOLS_PATTERN) || between_gap.match?(/[,;]/)) ? between_gap : " "
          else
            " "
          end
        elsif pending_wrapper_seps.any?
          pending_wrapper_seps.reverse.join
        else
          ""
        end
        pending_wrapper_seps.clear
        if audio_ext && metadata_tags.any?
          ext_sep = metadata_tags.last.start_with?("[", "(") ? " " : ""
          metadata_tags << "[#{audio_ext}]#{ext_sep}"
        end
        metadata_tags << "[#{kind == :meta ? match[:meta] : match[:word]}]#{gap_text}"
        prev_tag_start = span_start
        audio_ext = nil
        cursor = span_start
        gap_end = span_start
        next
      end
      if kind == :ext
        ext_match = match[0].match(AUDIO_EXTENSION_TOKEN)
        audio_ext = ext_match[:audio].downcase if ext_match
      elsif kind == :usenet
        peeled_usenet = true
      end
      if span_end < gap_end
        wrapper_gap = source.byteslice(span_end...gap_end).tr("\"'“”‘’", " ").gsub(/\s+/, " ")
        if wrapper_gap.match?(CONTINUATION_SYMBOLS_PATTERN) || wrapper_gap.match?(/[,;]/)
          if metadata_tags.any?
            metadata_tags << wrapper_gap
          else
            pending_wrapper_seps << if wrapper_gap.match?(CONTINUATION_SYMBOLS_PATTERN)
              wrapper_gap
            elsif peeled_wrapper
              "#{wrapper_gap}[ ]"
            else
              wrapper_gap
            end
          end
        end
      end
      cursor = span_start
      gap_end = span_start
      peeled_wrapper = true
      prev_tag_start = nil
      unconfirmed_word_checkpoint = nil
    end

    if unconfirmed_word_checkpoint && !peeled_wrapper
      cursor, saved_tags_length, peeled_wrapper, audio_ext, prev_tag_start, gap_end, pending_wrapper_seps = unconfirmed_word_checkpoint
      metadata_tags.slice!(saved_tags_length..)
      span_idx = sorted_spans.length - 1
    end

    if peeled_wrapper || metadata_tags.any?
      while cursor > first_title_end
        win_start = [ cursor - 96, first_title_end ].max
        win_start += 1 while win_start < cursor && (source.getbyte(win_start) & 0xC0) == 0x80
        window = source.byteslice(win_start...cursor)
        trimmed_window = window.sub(WRAPPER_BOUNDARY_SEPARATORS, "")
        new_cursor = win_start + trimmed_window.bytesize
        break if new_cursor == cursor

        span_idx -= 1 while span_idx >= 0 && sorted_spans[span_idx].begin >= cursor
        if span_idx >= 0 && sorted_spans[span_idx].end > new_cursor
          new_cursor = sorted_spans[span_idx].end
          break if new_cursor >= cursor
        end
        cursor = new_cursor
        break unless trimmed_window.empty?
      end
    end

    peeled_head = (peeled_wrapper || metadata_tags.any?) ? source.byteslice(0...cursor) : source
    collected_trailer = metadata_tags.empty? ? "" : " #{metadata_tags.reverse.join}"
    [ peeled_head, peeled_wrapper, audio_ext, collected_trailer, peeled_usenet ]
  end

  def strip_trailing_wrappers(source, allow_bare_narrator_trailer: false, raw_source: source)
    sorted_spans = merge_spans(protected_title_spans(source))
    first_title_end = sorted_spans.first&.end || 0
    peeled_head, peeled_wrapper, audio_ext, collected_trailer, peeled_usenet = peel_trailing_suffix(source, sorted_spans, first_title_end)
    return [ source, false, false, false ] unless peeled_wrapper

    if peeled_usenet && unprotected_chaptered_token?(raw_source)
      return [ source, false, true, true ]
    end

    prefix_codec = wrapper_prefix_audio_codec(peeled_head, audio_ext, sorted_spans: sorted_spans, first_title_end: first_title_end, usenet_wrapped: peeled_usenet)
    trailer_status = metadata_only_trailer_status(
      collected_trailer,
      prefix: peeled_head,
      sorted_spans: sorted_spans,
      first_title_end: first_title_end,
      allow_bare_narrator_trailer: allow_bare_narrator_trailer,
      allow_scene_group_prefix: true,
      leading_codec: prefix_codec.present?
    )
    return [ source, false, trailer_status == :contradictory, false ] unless trailer_status == :ok

    preserve_audio_ext = audio_ext &&
      !peeled_head.match?(/[,;&+|~→×\u2715\u2716\u2A2F\u2795]\s*\z/) &&
      (TitleKey.normalize_decimal_digits(peeled_head).match?(BARE_AUDIO_BITRATE_SUFFIX) ||
        (!peeled_head.match?(TRAILING_SCENE_GROUP) &&
          collected_trailer.match?(/\A[\s._\-\u2010-\u2015\u2212]*[\(\[]\s*\p{Nd}{2,3}\s*[\)\]]/)))
    separator = preserve_audio_ext ? " #{audio_ext} " : " "
    [ "#{peeled_head}#{separator}#{collected_trailer}", true, false, peeled_usenet ]
  end

  def usenet_release?
    if @search_result.respond_to?(:download_type)
      @search_result.download_type == "usenet"
    else
      @search_result.respond_to?(:usenet?) && @search_result.usenet?
    end
  end

  def unprotected_chaptered_token?(source)
    return false unless source.match?(/(?<![[:alnum:]])chaptered(?![[:alnum:]])/i)

    title_spans = merge_spans(protected_title_spans(source))
    first_title_end = title_spans.first&.end
    protected_spans = merge_spans(title_spans + protected_chaptered_metadata_spans(source))
    audiobook = @parsed[:format] == :audiobook || @book.audiobook?
    vetoed_mask = audiobook && first_title_end ? vetoed_chaptered_mask(source) : nil
    span_index = 0
    found = false
    source.scan(/(?<![[:alnum:]])chaptered(?![[:alnum:]])/i) do
      span_start, span_end = Regexp.last_match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
      next if span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])

      if audiobook && first_title_end && span_start >= first_title_end
        in_vetoed_group = vetoed_mask && vetoed_mask[span_start].positive?
        next if !in_vetoed_group && valid_audiobook_chaptered_boundaries?(source, span_start, span_end)
      end

      found = true
      break
    end
    found
  end

  def vetoed_chaptered_mask(source)
    limit = source.bytesize
    diff = Array.new(limit + 1, 0)
    square_stack = []
    paren_stack = []
    has_veto = false
    pos = 0
    while pos < limit
      byte = source.getbyte(pos)
      if byte == 0x5B
        square_stack << pos
      elsif byte == 0x28
        paren_stack << pos
      elsif byte == 0x5D || byte == 0x29
        open_pos = byte == 0x5D ? square_stack.pop : paren_stack.pop
        if open_pos
          prefixed_dash = open_pos >= 1 && source.getbyte(open_pos - 1) == 0x2D &&
            !(open_pos >= 2 && (source.getbyte(open_pos - 2) == 0x5D || source.getbyte(open_pos - 2) == 0x29))
          suffixed_dash = pos + 1 < limit && source.getbyte(pos + 1) == 0x2D &&
            !(pos + 2 < limit && (source.getbyte(pos + 2) == 0x5B || source.getbyte(pos + 2) == 0x28))
          if prefixed_dash || suffixed_dash
            diff[open_pos] += 1
            diff[pos + 1] -= 1
            has_veto = true
          end
        end
      end
      pos += 1
    end
    return nil unless has_veto

    running = 0
    pos = 0
    while pos < limit
      running += diff[pos]
      diff[pos] = running
      pos += 1
    end
    diff
  end

  def valid_audiobook_chaptered_boundaries?(source, span_start, span_end)
    prev_raw = span_start.positive? ? source.getbyte(span_start - 1) : nil
    return false if prev_raw.nil? || prev_raw == 0x2D

    return true if span_end >= source.bytesize

    source.getbyte(span_end) != 0x2D
  end

  def protected_chaptered_metadata_spans(source)
    spans = []
    if @book.author.present?
      author_skeletons = field_bracket_skeletons(@book.author, include_article_strip: false)
      author_spans = phrase_spans_for_phrases(source, (author_phrase_lists + abbreviated_author_phrase_lists).uniq)
      spans.concat(filter_bracket_matched_spans(source, author_spans, author_skeletons))
      spans.concat(initial_credit_byte_spans(source, @book.author))
    end
    if @book.series.present?
      series_skeletons = field_bracket_skeletons(@book.series, include_article_strip: true)
      series_spans = phrase_spans_for_phrases(source, series_phrase_lists.reject(&:empty?).uniq)
      spans.concat(filter_bracket_matched_spans(source, series_spans, series_skeletons))
    end
    if @book.narrator.present?
      narrator_skeletons = field_bracket_skeletons(@book.narrator, include_article_strip: false)
      narrator_spans = phrase_spans_for_phrases(source, phrase_lists_for(@book.narrator).reject(&:empty?).uniq)
      spans.concat(filter_bracket_matched_spans(source, narrator_spans, narrator_skeletons))
    end
    spans
  end

  def field_bracket_skeletons(text, include_article_strip:)
    variants = SearchTitleVariantService.call(text).flat_map do |variant|
      list = [ variant ]
      if include_article_strip
        stripped = variant.sub(LEADING_SERIES_ARTICLE, "")
        list << stripped if stripped.present? && stripped != variant
      end
      list
    end
    variants.flat_map do |variant|
      next [] unless variant.match?(BRACKET_DELIMITER_PATTERN)

      bracket_skeletons(variant)
    end.to_set
  end

  def filter_bracket_matched_spans(source, spans, allowed_skeletons)
    spans.reject do |span|
      slice = source.byteslice(span)
      next false unless slice.match?(BRACKET_DELIMITER_PATTERN)
      next true if allowed_skeletons.empty?

      extended = extend_balanced_bracket_slice(source, span)
      extended.nil? || bracket_skeletons(extended).none? { |skeleton| allowed_skeletons.include?(skeleton) }
    end
  end

  def extend_balanced_bracket_slice(source, span)
    slice = source.byteslice(span)
    need_open_paren = 0
    need_open_sq = 0
    depth_paren = 0
    depth_sq = 0
    slice.each_char do |char|
      case char
      when "(", "\uFF08"
        depth_paren += 1
      when ")", "\uFF09"
        if depth_paren.positive?
          depth_paren -= 1
        else
          need_open_paren += 1
        end
      when "[", "\uFF3B"
        depth_sq += 1
      when "]", "\uFF3D"
        if depth_sq.positive?
          depth_sq -= 1
        else
          need_open_sq += 1
        end
      end
    end
    start_pos = span.begin
    while (need_open_paren.positive? || need_open_sq.positive?) && start_pos.positive?
      kind, width = open_bracket_step_before(source, start_pos)
      if kind == :space
        start_pos -= width
      elsif kind == :paren && need_open_paren.positive?
        need_open_paren -= 1
        start_pos -= width
      elsif kind == :sq && need_open_sq.positive?
        need_open_sq -= 1
        start_pos -= width
      else
        break
      end
    end
    return nil if need_open_paren.nonzero? || need_open_sq.nonzero?

    pos = span.end
    while (depth_paren.positive? || depth_sq.positive?) && pos < source.bytesize
      kind, width = close_bracket_step_at(source, pos)
      if kind == :space
        pos += width
      elsif kind == :paren && depth_paren.positive?
        depth_paren -= 1
        pos += width
      elsif kind == :sq && depth_sq.positive?
        depth_sq -= 1
        pos += width
      else
        break
      end
    end
    return nil if depth_paren.nonzero? || depth_sq.nonzero?

    source.byteslice(start_pos...pos)
  end

  def open_bracket_step_before(source, pos)
    byte = source.getbyte(pos - 1)
    return [ :space, 1 ] if byte == 32 || byte == 9
    return [ :paren, 1 ] if byte == 40
    return [ :sq, 1 ] if byte == 91
    return nil unless pos >= 3

    triple = source.byteslice(pos - 3, 3)
    return [ :space, 3 ] if triple == "\u3000"
    return [ :paren, 3 ] if triple == "\uFF08"
    return [ :sq, 3 ] if triple == "\uFF3B"

    nil
  end

  def close_bracket_step_at(source, pos)
    byte = source.getbyte(pos)
    return [ :space, 1 ] if byte == 32 || byte == 9
    return [ :paren, 1 ] if byte == 41
    return [ :sq, 1 ] if byte == 93
    return nil unless pos + 3 <= source.bytesize

    triple = source.byteslice(pos, 3)
    return [ :space, 3 ] if triple == "\u3000"
    return [ :paren, 3 ] if triple == "\uFF09"
    return [ :sq, 3 ] if triple == "\uFF3D"

    nil
  end

  def bracket_skeletons(text)
    normalized = text.to_s.tr("\uFF08\uFF09\uFF3B\uFF3D", "()[]")
    segments = normalized.scan(BRACKET_SKELETON_SEGMENT)
    modes = [ :canonical, :stripped ]
    modes << :split_apostrophe if normalized.match?(APOSTROPHE_CHAR_PATTERN)
    modes.map do |mode|
      segments.filter_map do |segment|
        if segment.length == 1 && "()[]".include?(segment)
          segment
        else
          key = case mode
          when :canonical
            TitleKey.new(SequenceMarker.neutralize(segment)).canonical
          when :stripped
            TitleKey.new(SequenceMarker.neutralize(segment)).stripped
          else
            TitleKey.new(SequenceMarker.neutralize(segment.gsub(APOSTROPHE_CHAR_PATTERN, " "))).canonical
          end
          key unless key.empty?
        end
      end.join(" ")
    end.uniq
  end

  def wrapper_prefix_audio_codec(peeled_head, audio_ext, sorted_spans:, first_title_end:, usenet_wrapped: false)
    return nil if peeled_head.match?(/[,;&+|~→×\u2715\u2716\u2A2F\u2795]\s*\z/)
    return audio_ext if audio_ext.present?

    if (group_match = peeled_head.match(TRAILING_SCENE_GROUP))
      span_start, span_end = group_match.byteoffset(:group)
      span = span_start...span_end
      format_prefix = group_match[:group].sub(SCENE_GROUP_NAME_SUFFIX, "")
      audio_fmt = format_prefix.match(AUDIO_FORMAT_TOKEN)&.[](:audio)&.downcase
      allow_audio_chaptered = audio_fmt.present? && !usenet_wrapped && (@parsed[:format] == :audiobook || @book.audiobook?)
      if span_start >= first_title_end &&
          sorted_spans.none? { |protected_span| spans_overlap?(span, protected_span) } &&
          group_match[:trailer].match?(/\A[\s"']*\z/) &&
          !disqualifying_scene_group?(group_match[:group_name], allow_audio_chaptered: allow_audio_chaptered)
        return audio_fmt
      end
    end
    peeled_head.match(active_audio_format_preceder)&.[](0)
  end

  def strip_trailing_scene_group(source, allow_bracketed_trailer:, allow_bare_narrator_trailer: false, usenet_wrapped: false)
    return [ source, false ] unless TRAILING_SCENE_GROUP.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    first_title_end = sorted_spans.first&.end || 0
    span_index = 0
    vetoed = false
    cleaned = source.gsub(TRAILING_SCENE_GROUP) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(:group)
      span = span_start...span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      trailer = match[:trailer]
      format_prefix = match[:group].sub(SCENE_GROUP_NAME_SUFFIX, "")
      audio_fmt = format_prefix.match(AUDIO_FORMAT_TOKEN)&.[](:audio)&.downcase
      trailer_status = if allow_bracketed_trailer
        metadata_only_trailer_status(
          trailer,
          prefix: source.byteslice(0...span_start),
          sorted_spans: sorted_spans,
          first_title_end: first_title_end,
          allow_bare_narrator_trailer: allow_bare_narrator_trailer,
          leading_codec: audio_fmt.present?
        )
      else
        trailer.match?(UNWRAPPED_SCENE_TRAILER) ? :ok : :invalid
      end
      allow_audio_chaptered = audio_fmt.present? && !usenet_wrapped && (@parsed[:format] == :audiobook || @book.audiobook?)
      if trailer_status == :contradictory
        vetoed = true
        match[0]
      elsif (span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])) ||
          span_start < first_title_end
        match[0]
      elsif disqualifying_scene_group?(match[:group_name], allow_audio_chaptered: allow_audio_chaptered)
        vetoed = true
        match[0]
      elsif trailer_status != :ok
        vetoed = true unless allow_bracketed_trailer || LEGACY_RELEASE_NOISE_WORDS_SET.include?(match[:group_name].downcase)
        match[0]
      else
        audio_fmt ? " #{audio_fmt} #{trailer}" : " #{trailer}"
      end
    end
    [ cleaned, vetoed ]
  end

  def vetoed_trailing_scene_group?(cleaned, usenet_wrapped: false)
    return false unless SCENE_GROUP_RUN_PATTERN.match?(cleaned)

    sorted_spans = merge_spans(protected_metadata_spans(cleaned))
    span_index = 0
    vetoed = false
    cleaned.scan(SCENE_GROUP_RUN_PATTERN) do
      run_match = Regexp.last_match
      run_start = run_match.byteoffset(:run).first
      in_format_chain = false
      in_audio_format_chain = false
      run_match[:run].scan(SCENE_GROUP_RUN_SEGMENT) do
        seg_match = Regexp.last_match
        seg = seg_match[0]
        down = seg.downcase
        seg_rel_start, seg_rel_end = seg_match.byteoffset(0)
        if in_format_chain && seg.match?(SCENE_GROUP_NAME_PATTERN)
          seg_span = (run_start + seg_rel_start)...(run_start + seg_rel_end)
          span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= seg_span.begin
          unless span_index < sorted_spans.length && spans_overlap?(seg_span, sorted_spans[span_index])
            if disqualifying_scene_group?(seg, allow_audio_chaptered: !usenet_wrapped && in_audio_format_chain && (@parsed[:format] == :audiobook || @book.audiobook?))
              vetoed = true
              break
            end
          end
        end
        if SCENE_GROUP_FORMAT_TOKENS.include?(down)
          in_format_chain = true
          in_audio_format_chain = down.match?(AUDIO_FORMAT_TOKEN)
        elsif in_format_chain
          in_format_chain = SCENE_GROUP_CHAIN_QUALIFIERS.include?(down) || down.match?(SCENE_GROUP_TECH_TOKEN)
          in_audio_format_chain = false unless in_format_chain
        else
          in_format_chain = false
          in_audio_format_chain = false
        end
      end
      break if vetoed
    end
    vetoed
  end

  def metadata_only_trailer_status(trailer, prefix:, sorted_spans:, first_title_end:, allow_bare_narrator_trailer: false, allow_scene_group_prefix: false, leading_codec: false)
    cleaned_prefix = strip_trailing_wrapper_prefix(
      prefix,
      allow_scene_group_prefix: allow_scene_group_prefix,
      sorted_spans: sorted_spans,
      first_title_end: first_title_end
    )
    pre_series_prefix = strip_pre_series_metadata_tags(cleaned_prefix)
    series_prefix = mask_non_content_spans_for_series_scan(pre_series_prefix)
    prior_series_positions = @book.series.blank? ? bracketed_series_positions_by_form(pre_series_prefix) : nil
    cleaned_trailer = strip_shared_metadata_tags(
      trailer,
      initial_last_token: scan_last_series_token(series_prefix),
      prior_series_positions: prior_series_positions
    )
    if (@parsed[:format] == :audiobook || @book.audiobook?) &&
        allow_bare_narrator_trailer && first_title_end.positive? && first_title_end <= cleaned_prefix.bytesize
      gap_initial = scan_last_series_token(
        mask_non_content_spans_for_series_scan(strip_pre_series_metadata_tags(cleaned_prefix.byteslice(0...first_title_end)))
      )
      raw_gap = mask_spans_in_slice(
        cleaned_prefix.byteslice(first_title_end..),
        sorted_spans,
        offset: first_title_end
      )
      gap_prefix = strip_shared_metadata_tags(raw_gap, initial_last_token: gap_initial)
      if bare_narrator_gap_clean?(gap_prefix)
        stripped_narrator = false
        last_checked_pos = 0
        gap_clean = true
        cleaned_trailer = cleaned_trailer.gsub(BARE_BRACKETED_NARRATOR_TAG) do
          match = Regexp.last_match
          next match[0] if stripped_narrator || !gap_clean

          tag_start, tag_end = match.byteoffset(0)
          if tag_start > last_checked_pos
            gap_clean = bare_narrator_gap_clean?(cleaned_trailer.byteslice(last_checked_pos...tag_start))
            last_checked_pos = tag_start
          end
          if gap_clean && plausible_bare_narrator_name?(match[:names])
            stripped_narrator = true
            stripped_bracket_replacement(cleaned_trailer, tag_start, tag_end)
          else
            match[0]
          end
        end
      end
    end
    narrator_phrases = recorded_narrator_phrase_lists
    sorted_series_phrases = expanded_recorded_series_phrases
    sorted_metadata_phrases = (narrator_phrases + sorted_series_phrases).sort_by { |phrase| -phrase.length }.uniq
    expected_series_position = recorded_series_position_tuple
    series_span_phrases = recorded_series_span_phrases
    metadata_span_phrases = trailer_metadata_span_phrases
    segments = trailer_segments_with_offsets(cleaned_trailer)
    inherited_series = false
    series_gap_state = nil
    awaiting_series_position = false
    dangling_marker_token = nil
    seen_bare_bitrate = false
    all_valid = segments.each_with_index.all? do |seg, seg_idx|
      prev_seg = seg_idx.positive? ? segments[seg_idx - 1] : nil
      next_seg = segments[seg_idx + 1]
      gap_before = prev_seg ? cleaned_trailer.byteslice(prev_seg[:end]...seg[:start]).to_s : cleaned_trailer.byteslice(0...seg[:start]).to_s
      gap_after = next_seg ? cleaned_trailer.byteslice(seg[:end]...next_seg[:start]).to_s : cleaned_trailer.byteslice(seg[:end]..).to_s
      if inherited_series && gap_before.match?(SERIES_GAP_FORBIDDEN_SEP)
        inherited_series = false
        series_gap_state = nil
      end
      segment = normalize_recorded_series_roman_one(seg[:text], inherited_series: inherited_series)
      neutralized = neutralize_for_position_check(segment)
      segment_forms = TitleKey.new(neutralized).phrase_forms
      if segment_forms.empty?
        return :contradictory if neutralized.match?(SIGNED_NEGATIVE_NUMBER)

        inherited_series = false
        series_gap_state = nil
        awaiting_series_position = false
        dangling_marker_token = nil
        next true
      end
      next false if any_form_has_numbered_partial_chapter?(segment_forms, metadata_phrases: sorted_metadata_phrases, trailer: true)

      segment_numbers = extract_segment_numbers(neutralized)
      series_spans = series_span_phrases.any? ? merge_spans(phrase_spans_for_phrases(neutralized, series_span_phrases)) : []
      metadata_spans = metadata_span_phrases.any? ? merge_spans(phrase_spans_for_phrases(neutralized, metadata_span_phrases)) : []
      inline_offsets = inline_series_number_offsets(neutralized, series_spans)
      year_led_metadata_segment = dangling_marker_token.present? &&
        !SERIES_SEQUENCE_UNIT_WORDS.include?(dangling_marker_token) &&
        bracketed_year_led_metadata_segment?(segment)
      list_before = gap_before.match?(/[,;]/) && (prev_seg.nil? || prev_seg[:text].match?(/[\)\]]\z/))
      list_after = gap_after.match?(/[,;]/) && next_seg && next_seg[:text].match?(/\A[\(\[]/)
      continuation_adjacent = gap_before.match?(LEADING_CONTINUATION_SEPARATOR) ||
        gap_after.match?(TRAILING_CONTINUATION_SEPARATOR) ||
        list_before ||
        list_after
      slash_before_bracket = gap_before.match?(/[\/\u2215\u2044\u2571\u29F8]/) && seg[:text].match?(/\A[\(\[]/)
      adjacent_codec_before = !awaiting_series_position && !continuation_adjacent && !slash_before_bracket && (
        (prev_seg && (prev_seg[:text] + gap_before).match?(active_audio_format_preceder)) ||
        (leading_codec && seg_idx.zero? && trailer.lstrip.start_with?(seg[:text]))
      )
      adjacent_codec_after = !awaiting_series_position && !continuation_adjacent && next_seg &&
        (gap_after + next_seg[:text]).match?(active_audio_format_follower)
      adjacent_vbr = !awaiting_series_position && !continuation_adjacent && (
        (prev_seg && prev_seg[:text].match?(VBR_TOKEN)) ||
        (next_seg && next_seg[:text].match?(VBR_TOKEN)) ||
        (seg_idx.zero? && cleaned_prefix.match?(/(?<![[:alnum:]])vbr[\s._\-\u2010-\u2015\u2212\)\]]*\z/i))
      )
      seg_last_vbr_pos = last_vbr_byte_offset(neutralized)
      non_series_numbers = filter_non_series_numbers(
        segment_numbers,
        metadata_spans,
        inline_series_offsets: inline_offsets,
        allow_publication_year: dangling_marker_token.nil? || year_led_metadata_segment,
        source: neutralized,
        adjacent_vbr: adjacent_vbr,
        last_vbr_pos: seg_last_vbr_pos
      )
      non_exempt_indices = non_series_numbers.each_with_object(Set.new) { |entry, set| set << entry[:index] }
      adjacent_offsets = series_spans.any? ? adjacent_series_position_offsets(neutralized, series_spans) : EMPTY_SET
      series_position_ends = series_position_end_offsets(non_series_numbers, adjacent_offsets)
      if neutralized.match?(SIGNED_NEGATIVE_NUMBER)
        verified_neg_spans = if expected_series_position.is_a?(Array) && expected_series_position.first == :negative
          non_series_numbers.filter_map do |entry|
            next unless entry[:negative] && entry[:tuple] == expected_series_position
            next unless adjacent_offsets.include?(entry[:match_start]) || inherited_series

            signed_entry_span(neutralized, entry)
          end
        else
          []
        end
        signed_exempt = verified_neg_spans.any? ? merge_spans(metadata_spans + verified_neg_spans) : metadata_spans
        return :contradictory if signed_negative_outside_spans?(neutralized, signed_exempt)
      end
      first_num = segment_numbers.first
      allow_after_closed_media = if dangling_marker_token &&
          SPLIT_MEDIUM_UNIT_WORDS.include?(dangling_marker_token) &&
          segment.match?(/\A[\(\[]/) &&
          first_num &&
          first_num[:frac].nil? &&
          !first_num[:explicit_sequence] &&
          !first_num[:negative] &&
          first_num[:whole].to_i >= 1
        neutralized.byteslice(first_num[:span].end, 32).to_s.scrub.match?(EXPLICIT_MEDIA_UNIT_FOLLOWER)
      else
        false
      end
      accepted_quantity_indices = Set.new
      quantity_numbers, position_numbers = non_series_numbers.partition do |entry|
        is_qty = (dangling_marker_token.nil? || year_led_metadata_segment || allow_after_closed_media) &&
          non_series_quantity_number?(
            neutralized,
            entry,
            all_entries: segment_numbers,
            non_exempt_indices: non_exempt_indices,
            accepted_quantity_indices: accepted_quantity_indices,
            series_position_ends: series_position_ends,
            inline_series_offsets: inline_offsets,
            adjacent_codec_before: adjacent_codec_before,
            adjacent_codec_after: adjacent_codec_after,
            adjacent_vbr: adjacent_vbr,
            protected_spans: metadata_spans
          )
        accepted_quantity_indices << entry[:index] if is_qty
        is_qty
      end
      return :contradictory if position_numbers.any? do |entry|
        strict_bitrate_range_start?(
          neutralized,
          entry,
          adjacent_vbr: adjacent_vbr,
          allow_spaced_dash: !adjacent_offsets.include?(entry[:match_start]),
          last_vbr_pos: seg_last_vbr_pos
        ) || recorded_series_position_continues_into_range_or_list?(neutralized, entry[:span].end)
      end

      allowed_quantity_tokens = quantity_numbers.each_with_object(Set.new) do |entry, set|
        if entry[:frac].nil? &&
            ((BARE_AUDIO_BITRATES.include?(entry[:whole]) && !entry_followed_by_media_unit?(neutralized, entry, segment_numbers)) ||
              entry_followed_by_bitrate_range?(neutralized, entry, segment_numbers))
          return :contradictory if seen_bare_bitrate

          seen_bare_bitrate = true
        end
        set << entry[:whole]
        set << entry[:frac] if entry[:frac]
      end
      has_series = sorted_series_phrases.any? && segment_forms.any? { |form| trailer_covered_positions(form, sorted_series_phrases).any? }
      canonical_tokens = TitleKey.new(neutralized).canonical.split
      pure_position_segment = segment.match?(/\A[\(\[]/) &&
        !segment.match?(SERIES_GAP_FORBIDDEN_SEP) &&
        position_numbers.any? &&
        canonical_tokens.any? &&
        canonical_tokens.all? { |t| t == "volume" || t.match?(/\A\d+\z/) }
      forbidden_sep_before_bracket = (slash_before_bracket || gap_before.match?(SERIES_GAP_FORBIDDEN_SEP)) && seg[:text].match?(/\A[\(\[]/)
      effective_metadata_phrases = forbidden_sep_before_bracket ? sorted_series_phrases : sorted_metadata_phrases
      valid = segment_forms.any? do |form|
        metadata_only_trailer_form?(
          form,
          effective_metadata_phrases,
          sorted_series_phrases,
          non_series_numbers: position_numbers,
          allowed_quantity_tokens: allowed_quantity_tokens,
          expected_series_position: expected_series_position,
          inherited_series: inherited_series && pure_position_segment
        )
      end
      awaiting_series_position = has_series && position_numbers.empty? && inline_offsets.empty?
      if has_series
        inherited_series = true
        series_gap_state = { unit_counts: {}, clocks: 0, bare_bitrate: false, prev_codec: false }
      elsif inherited_series && pure_position_segment && expected_series_position.is_a?(Array)
        inherited_series = true
        series_gap_state = nil
      elsif inherited_series &&
          valid &&
          position_numbers.empty? &&
          dangling_marker_token.nil? &&
          expected_series_position.is_a?(Array) &&
          series_gap_state &&
          trailer_segment_valid_recorded_series_gap?(segment, series_gap_state, gap_after + (next_seg ? next_seg[:text] : ""))
        inherited_series = true
      else
        inherited_series = false
        series_gap_state = nil
      end
      trimmed_segment = segment.sub(TRAILING_BRACKET_YEAR_SEPARATORS, "")
      last_token = canonical_tokens.last
      unit_match = trimmed_segment.match(SPLIT_UNIT_WORD_AT_END)
      qualified_source = segment.match?(/[\)\]]\s*\z/) &&
        unit_match &&
        qualified_closed_media_source?(trimmed_segment, unit_match.byteoffset(0).first, unit_match[0].downcase)
      dangling_marker_token = if last_token.present? &&
          last_token != "chapters" &&
          SEQUENCE_MARKER_WORDS_SET.include?(last_token) &&
          !trimmed_segment.match?(TRAILING_QUANTITY_OR_FILE_STRUCTURE) &&
          !qualified_source
        last_token
      end
      valid
    end
    all_valid ? :ok : :invalid
  end

  def trailer_segment_valid_recorded_series_gap?(segment, gap_state, after_seg)
    if segment.match?(/\A[\(\[]/)
      return valid_recorded_series_bracket_gap?(segment, gap_state, after_seg)
    end

    return false if segment.match?(SERIES_GAP_FORBIDDEN_SEP)

    raw_tokens = segment.scan(/[\p{L}\p{N}]+/)
    return false if raw_tokens.empty?

    noise = ignorable_release_tokens
    bitrate_context_words = active_audio_bitrate_context_words
    trial_prev_codec = gap_state[:prev_codec]
    trial_bare_bitrate = gap_state[:bare_bitrate]
    raw_tokens.each_with_index do |raw_token, idx|
      token = TitleKey.new(raw_token).canonical
      if valid_recorded_series_gap_token?(token, noise)
        trial_prev_codec = true if bitrate_context_words.include?(token)
      elsif token.match?(/\A\d+\z/) && !trial_bare_bitrate && BARE_AUDIO_BITRATES.include?(token)
        next_token = raw_tokens[idx + 1] ? TitleKey.new(raw_tokens[idx + 1]).canonical : nil
        if trial_prev_codec || (next_token && bitrate_context_words.include?(next_token))
          trial_bare_bitrate = true
          trial_prev_codec = false
        else
          return false
        end
      else
        return false
      end
    end
    gap_state[:prev_codec] = trial_prev_codec
    gap_state[:bare_bitrate] = trial_bare_bitrate
    true
  end

  def trailer_segments_with_offsets(source)
    segments = []
    cursor = 0
    source.scan(/[\(\[][^\(\[\)\]]+[\)\]]/) do
      match = Regexp.last_match
      seg_start, seg_end = match.byteoffset(0)
      if seg_start > cursor
        gap = source.byteslice(cursor...seg_start)
        segments << { text: gap, start: cursor, end: seg_start } if gap.match?(/[\p{L}\p{N}]/)
      end
      segments << { text: match[0], start: seg_start, end: seg_end }
      cursor = seg_end
    end
    if cursor < source.bytesize
      tail = source.byteslice(cursor..)
      segments << { text: tail, start: cursor, end: source.bytesize } if tail.match?(/[\p{L}\p{N}]/)
    end
    segments
  end

  def normalize_recorded_series_roman_one(source, inherited_series: false)
    return source if @book.series.blank? || !source.match?(/[Ii]/)

    title_spans = merge_spans(protected_title_spans(source))
    series_spans = merge_spans(phrase_spans_for_phrases(source, recorded_series_span_phrases))
    first_title = title_spans.first
    active_series_spans = first_title ? series_spans.reject { |span| spans_overlap?(span, first_title) } : series_spans
    offsets = active_series_spans.any? ? adjacent_series_position_offsets(source, active_series_spans) : Set.new
    if inherited_series && (lead = source.match(/\A[\(\[][\s._\-\u2010-\u2015\u2212,:;#]*/))
      offsets << lead.byteoffset(0).last
    end
    return source if offsets.empty?

    sorted_offsets = offsets.to_a.sort
    replacements = []
    span_index = 0
    sorted_offsets.each do |pos|
      next if pos >= source.bytesize
      next unless source.getbyte(pos) == 73 || source.getbyte(pos) == 105

      if pos.positive?
        prev_start = [ pos - 4, 0 ].max
        prev_start += 1 while prev_start < pos && (source.getbyte(prev_start) & 0xC0) == 0x80
        next if source.byteslice(prev_start...pos).match?(/[\p{L}\p{N}]\z/)
      end

      after_pos = pos + 1
      if after_pos < source.bytesize
        after_end = [ after_pos + 4, source.bytesize ].min
        after_end -= 1 while after_end < source.bytesize && after_end > after_pos && (source.getbyte(after_end) & 0xC0) == 0x80
        next if source.byteslice(after_pos...after_end).match?(/\A[\p{L}\p{N}'’]/)
      end

      span_index += 1 while span_index < title_spans.length && title_spans[span_index].end <= pos
      next if span_index < title_spans.length && spans_overlap?(pos...after_pos, title_spans[span_index])

      replacements << pos
    end
    return source if replacements.empty?

    rebuilt = +""
    cursor = 0
    replacements.each do |pos|
      next if pos < cursor

      rebuilt << source.byteslice(cursor...pos) if pos > cursor
      rebuilt << "1"
      cursor = pos + 1
    end
    rebuilt << source.byteslice(cursor..) if cursor < source.bytesize
    rebuilt
  end

  def build_position_tuple(match)
    negative = match[:sign] == "-" || match[:sign] == "\u2212"
    whole = match[:whole] ? match[:whole].to_i : 0
    frac = (match[:frac] || match[:lead_frac])&.sub(/0+\z/, "")
    return [ :negative, whole, frac.to_s ] if negative

    frac.present? ? [ whole, frac ] : [ whole ]
  end

  def recorded_series_position_tuple
    return @recorded_series_position_tuple if instance_variable_defined?(:@recorded_series_position_tuple)

    @recorded_series_position_tuple = compute_recorded_series_position_tuple
  end

  def compute_recorded_series_position_tuple
    return nil if @book.series_position.blank?

    raw = TitleKey.normalize_decimal_digits(@book.series_position.to_s.scrub).strip
    if (match = raw.match(RECORDED_POSITION_DECIMAL))
      return build_position_tuple(match)
    end

    if (roman_match = raw.match(RECORDED_POSITION_ROMAN_CANDIDATE))
      neutralized_roman = SequenceMarker.neutralize("volume #{roman_match[:roman]}")
      if (num_match = neutralized_roman.match(/\Avolume (\d+)\z/))
        return [ num_match[1].to_i ]
      end
    end

    neutralized = SequenceMarker.neutralize(raw).strip
    if (match = neutralized.match(RECORDED_POSITION_DECIMAL))
      return build_position_tuple(match)
    end

    UNPARSEABLE_SERIES_POSITION
  end

  def neutralize_for_position_check(source)
    prepared = if ZERO_PADDED_COMMA_LIST.match?(source)
      gsub_outside_spans(source, ZERO_PADDED_COMMA_LIST) do |match|
        TitleKey.normalize_decimal_digits(match[1]).start_with?("0") ? "#{match[1]}, " : match[0]
      end
    else
      source
    end
    return SequenceMarker.neutralize(prepared) unless SIGNED_SEQUENCE_MARKER.match?(prepared)

    replaced = false
    preserved = gsub_outside_spans(prepared, SIGNED_SEQUENCE_MARKER) do
      replaced = true
      "volumesignedneg"
    end
    neutralized = SequenceMarker.neutralize(preserved)
    replaced ? neutralized.gsub("volumesignedneg", "volume \u2212") : neutralized
  end

  def extract_segment_numbers(neutralized)
    numbers = []
    neutralized.scan(SEGMENT_NUMBER_PATTERN) do
      match = Regexp.last_match
      if match[:whole]
        whole = TitleKey.normalize_decimal_digits(match[:whole])
        raw_frac = match[:frac] || match[:cfrac]
        frac = raw_frac ? TitleKey.normalize_decimal_digits(raw_frac) : nil
        span_start, span_end = match.byteoffset(:whole)
        trimmed = frac&.sub(/0+\z/, "")
        split_comma_list = !match[:cfrac].nil? &&
          ((whole.length > 1 && whole.start_with?("0")) ||
            (trimmed.empty? && frac.length > 1 && !neutralized.byteslice(match.byteoffset(:cfrac).last, 24).to_s.scrub.match?(FRACTIONAL_AUDIO_UNIT_FOLLOWER)))
        negative = !match[:seq_neg].nil?
        if !negative && match[:seq].nil? && span_start.positive?
          sign_start = [ span_start - 8, 0 ].max
          sign_start += 1 while sign_start < span_start && (neutralized.getbyte(sign_start) & 0xC0) == 0x80
          prefix = neutralized.byteslice(sign_start...span_start)
          negative = (sign_start.zero? && prefix.match?(/\A[\-\u2212]\z/)) || prefix.match?(NEGATIVE_NUMBER_SIGN_PREFIX)
        end
        if split_comma_list
          first_tuple = negative ? [ :negative, whole.to_i, "" ] : [ whole.to_i ]
          numbers << {
            index: numbers.length,
            decimal: true,
            negative: negative,
            comma_frac: false,
            whole: whole,
            frac: nil,
            tuple: first_tuple,
            explicit_sequence: !match[:seq].nil?,
            match_start: match.byteoffset(0).first,
            span: span_start...span_end
          }
          cfrac_start, cfrac_end = match.byteoffset(:cfrac)
          numbers << {
            index: numbers.length,
            decimal: true,
            negative: false,
            comma_frac: false,
            whole: frac,
            frac: nil,
            tuple: [ frac.to_i ],
            explicit_sequence: false,
            match_start: cfrac_start,
            span: cfrac_start...cfrac_end
          }
        else
          end_byte = if match[:frac]
            match.byteoffset(:frac).last
          elsif match[:cfrac]
            match.byteoffset(:cfrac).last
          else
            span_end
          end
          tuple = if negative
            [ :negative, whole.to_i, trimmed.to_s ]
          elsif trimmed.present?
            [ whole.to_i, trimmed ]
          else
            [ whole.to_i ]
          end
          numbers << {
            index: numbers.length,
            decimal: true,
            negative: negative,
            comma_frac: !match[:cfrac].nil?,
            whole: whole,
            frac: frac,
            tuple: tuple,
            explicit_sequence: !match[:seq].nil?,
            match_start: match.byteoffset(0).first,
            span: span_start...end_byte
          }
        end
      elsif match[:roman]
        value = ROMAN_SEGMENT_VALUES[match[:roman].downcase]
        next unless value

        span_start, span_end = match.byteoffset(:roman)
        numbers << {
          index: numbers.length,
          decimal: false,
          whole: value.to_s,
          frac: nil,
          tuple: [ value ],
          explicit_sequence: !match[:seq].nil?,
          match_start: match.byteoffset(0).first,
          span: span_start...span_end
        }
      end
    end
    numbers
  end

  def inline_series_number_offsets(neutralized, series_spans)
    return EMPTY_SET if series_spans.empty?

    scanner = StringScanner.new(neutralized)
    offsets = Set.new
    series_spans.each do |span|
      next if span.end >= neutralized.bytesize

      scanner.pos = span.end
      scanner.skip(INLINE_SERIES_NUMBER_SEPARATOR)
      offsets << scanner.pos
    end
    offsets
  end

  def dangling_split_unit_before_token?(gap, year_token: false, year_tail: "", allow_closed_media_unit: false, allow_unbracketed_source_year: true)
    trimmed = gap.sub(TRAILING_BRACKET_YEAR_SEPARATORS, "")
    return false if trimmed.empty?

    match = trimmed.match(SPLIT_UNIT_WORD_AT_END)
    return false unless match

    unit_down = match[0].downcase
    trailing_sep = gap.byteslice(trimmed.bytesize..)
    bracket_delimited = trailing_sep.include?("]") || trailing_sep.include?(")")
    return false if unit_down == "chapters" && bracket_delimited
    return false if allow_closed_media_unit && bracket_delimited && SPLIT_MEDIUM_UNIT_WORDS.include?(unit_down)
    return false if unit_down == "pt" && year_token
    if year_token && !SERIES_SEQUENCE_UNIT_WORDS.include?(unit_down)
      open_bracket = trailing_sep.match(/([\(\[])[^\(\[]*\z/)&.[](1)
      return false if open_bracket && bracketed_year_metadata_tail?(year_tail, open_bracket: open_bracket)
      if !bracket_delimited
        if (source_open = qualified_source_bracket_open(trimmed, match.byteoffset(0).first, unit_down))
          return false if valid_source_qualified_year_tail?(year_tail, open_bracket: source_open)
        elsif allow_unbracketed_source_year && unbracketed_source_qualified_unit?(trimmed, match.byteoffset(0).first, unit_down)
          return false
        end
      end
    end
    return false if trimmed.match?(TRAILING_QUANTITY_OR_FILE_STRUCTURE)
    return false if bracket_delimited && qualified_closed_media_source?(trimmed, match.byteoffset(0).first, unit_down)

    true
  end

  def unbracketed_source_qualified_unit?(trimmed, unit_match_start, unit_down)
    return false unless SOURCE_MEDIUM_UNIT_WORDS.include?(unit_down)

    win_start = [ unit_match_start - 32, 0 ].max
    win_start += 1 while win_start < unit_match_start && (trimmed.getbyte(win_start) & 0xC0) == 0x80
    before_unit = trimmed.byteslice(win_start...unit_match_start)
    word_match = before_unit.match(TRAILING_SOURCE_QUALIFIER_WORD)
    !word_match.nil? && SOURCE_QUALIFIER_WORDS.include?(word_match[:word].downcase)
  end

  def qualified_closed_media_source?(trimmed, unit_match_start, unit_down)
    !qualified_source_bracket_open(trimmed, unit_match_start, unit_down).nil?
  end

  def qualified_source_bracket_open(trimmed, unit_match_start, unit_down)
    return nil unless SPLIT_MEDIUM_UNIT_WORDS.include?(unit_down)

    before_unit = trimmed.byteslice(0...unit_match_start)
    last_open = before_unit.rindex(/[\(\[]/)
    return nil unless last_open

    after_open = before_unit[(last_open + 1)..]
    return nil if after_open.match?(/[\)\]]/)

    inside_before = after_open.strip
    return nil unless inside_before.present? &&
      (ignorable_slash_metadata_segment?(inside_before, allow_year: true) ||
        inside_before.match?(EXACT_CLOCK_DURATION_TOKEN))

    before_unit[last_open]
  end

  def valid_source_qualified_year_tail?(year_tail, open_bracket:)
    close_match = if open_bracket == "("
      year_tail.match(/\A\s*\)/)
    elsif open_bracket == "["
      year_tail.match(/\A\s*\]/)
    else
      return false
    end
    if close_match
      after_close = year_tail.byteslice(close_match.byteoffset(0).last..)
      return !contradictory_ratio_continuation?(after_close, closed_ratio: true, initial_unit: :none)
    end

    return false unless bracketed_year_metadata_tail?(year_tail, open_bracket: open_bracket)

    meta_match = year_tail.match(BRACKETED_YEAR_METADATA_TAIL)
    after_close = year_tail.byteslice(meta_match.byteoffset(0).last..)
    !contradictory_ratio_continuation?(after_close, closed_ratio: true, initial_unit: :none)
  end

  def bracketed_year_led_metadata_segment?(segment)
    match = segment.match(BRACKETED_YEAR_LED_SEGMENT)
    return false unless match
    return false unless TitleKey.normalize_decimal_digits(match[:digits]).match?(PUBLICATION_YEAR_TOKEN)

    bracketed_year_metadata_tail?(match[:tail], open_bracket: match[:open])
  end

  def bracketed_year_metadata_tail?(tail, open_bracket:)
    match = tail.match(BRACKETED_YEAR_METADATA_TAIL)
    return false unless match
    return false unless (open_bracket == "(" && match[:close] == ")") || (open_bracket == "[" && match[:close] == "]")

    raw_inner = TitleKey.normalize_decimal_digits(match[:inner])
    return false if raw_inner.match?(SIGNED_NEGATIVE_NUMBER)

    clock_count = 0
    raw_inner.scan(INNER_CLOCK_DURATION_TOKEN) do
      clock_count += 1
      return false if clock_count > 1
    end

    had_structured_meta = clock_count == 1 || raw_inner.match?(INNER_DECIMAL_QUANTITY_TOKEN)
    cleaned_inner = raw_inner.gsub(INNER_CLOCK_DURATION_TOKEN, " ").gsub(INNER_DECIMAL_QUANTITY_TOKEN, " ")

    has_codec_adjacent_bitrate = codec_adjacent_bare_bitrate?(cleaned_inner)
    tokens = TitleKey.new(SequenceMarker.neutralize(cleaned_inner)).canonical.split
    return had_structured_meta if tokens.empty?

    noise_tokens = ignorable_release_tokens
    bitrate_context_words = active_audio_bitrate_context_words
    has_metadata_token = had_structured_meta
    seen_bare_bitrate = false
    index = 0
    while index < tokens.length
      token = tokens[index]
      if token.match?(/\A\d+\z/)
        follower = tokens[index + 1]
        if follower.present? && NUMBERED_CHAPTER_NON_POSITION_FOLLOWERS.include?(follower)
          has_metadata_token = true
          index += 2
          next
        elsif !seen_bare_bitrate && has_codec_adjacent_bitrate && BARE_AUDIO_BITRATES.include?(token) &&
            follower.present? && bitrate_context_words.include?(follower)
          seen_bare_bitrate = true
          has_metadata_token = true
          index += 2
          next
        elsif !seen_bare_bitrate && has_codec_adjacent_bitrate && BARE_AUDIO_BITRATES.include?(token) &&
            index.positive? && bitrate_context_words.include?(tokens[index - 1])
          seen_bare_bitrate = true
          has_metadata_token = true
          index += 1
          next
        end
        return false
      end
      return false if token == "of" || token == "abridged" || token == "abr"
      return false if SEQUENCE_MARKER_WORDS_SET.include?(token) || SPLIT_MEDIUM_UNIT_WORDS.include?(token)

      if noise_tokens.include?(token) || token.match?(COMPACT_AUDIO_TECH_TOKEN)
        has_metadata_token = true
      elsif !RELEASE_STOPWORDS.include?(token)
        return false
      end
      index += 1
    end
    has_metadata_token
  end

  def filter_non_series_numbers(segment_numbers, series_spans, inline_series_offsets: EMPTY_SET, allow_publication_year: true, source: nil, adjacent_vbr: false, last_vbr_pos: :unset)
    return [] if segment_numbers.empty?

    resolved_last_vbr_pos = (last_vbr_pos == :unset) ? (source ? last_vbr_byte_offset(source) : nil) : last_vbr_pos
    span_index = 0
    cursor = 0
    prev_was_small_number = false
    filtered = []
    segment_numbers.each do |entry|
      span = entry[:span]
      preceded_by_unit = false
      if source
        if entry[:match_start] > cursor
          gap = mask_spans_in_slice(source.byteslice(cursor...entry[:match_start]), series_spans, offset: cursor)
          trimmed = gap.sub(TRAILING_BRACKET_YEAR_SEPARATORS, "")
          unless trimmed.empty?
            is_pub_year = entry[:frac].nil? && !entry[:explicit_sequence] && entry[:whole].match?(PUBLICATION_YEAR_TOKEN)
            tail = is_pub_year ? source.byteslice(span.end, 96).to_s.scrub : ""
            after_span = source.byteslice(span.end, 32).to_s.scrub
            is_explicit_media_qty = entry[:frac].nil? &&
              !entry[:explicit_sequence] &&
              !entry[:negative] &&
              entry[:whole].to_i >= 1 &&
              after_span.match?(EXPLICIT_MEDIA_UNIT_FOLLOWER)
            preceded_by_unit = if prev_was_small_number && trimmed.match?(LEADING_QUANTITY_MEDIA_UNIT_ONLY)
              false
            else
              dangling_split_unit_before_token?(gap, year_token: is_pub_year, year_tail: tail, allow_closed_media_unit: is_explicit_media_qty)
            end
          end
        end
        cursor = span.end
        prev_was_small_number = entry[:frac].nil? && !entry[:explicit_sequence] && !entry[:negative]
      end
      span_index += 1 while span_index < series_spans.length && series_spans[span_index].end <= span.begin
      overlaps_series = span_index < series_spans.length && spans_overlap?(span, series_spans[span_index])
      publication_year = allow_publication_year &&
        !preceded_by_unit &&
        !entry[:explicit_sequence] &&
        !entry[:negative] &&
        entry[:frac].nil? &&
        entry[:whole].match?(PUBLICATION_YEAR_TOKEN) &&
        !inline_series_offsets.include?(entry[:match_start]) &&
        !(source && strict_bitrate_range_start?(source, entry, adjacent_vbr: adjacent_vbr, last_vbr_pos: resolved_last_vbr_pos))
      next if overlaps_series || publication_year

      filtered << (preceded_by_unit ? entry.merge(preceded_by_unit: true) : entry)
    end
    filtered
  end

  def recorded_series_span_texts
    return [] if @book.series.blank?

    SearchTitleVariantService.call(@book.series).flat_map do |variant|
      stripped = variant.sub(LEADING_SERIES_ARTICLE, "")
      candidates = [ variant ]
      candidates << stripped if stripped.present? && stripped != variant
      candidates
    end.uniq
  end

  def conflicting_recorded_series_position?(source, raw_title: nil, extra_observed_positions: [])
    return false unless @book.series.present?

    expected = recorded_series_position_tuple
    return true if expected.nil? && extra_observed_positions.uniq.length > 1
    series_span_phrases = recorded_series_span_phrases
    return false if series_span_phrases.empty?

    neutralized = neutralize_for_position_check(source)
    title_spans = merge_spans(protected_title_spans(neutralized))
    first_title_span = title_spans.first
    series_spans = merge_spans(phrase_spans_for_phrases(neutralized, series_span_phrases))
    active_series_spans = first_title_span ? series_spans.reject { |s| spans_overlap?(s, first_title_span) } : series_spans
    return false if active_series_spans.empty?

    extra_exempt_spans = extra_exempt_span_phrases.any? ? phrase_spans_for_phrases(neutralized, extra_exempt_span_phrases) : []
    usenet_span = usenet_subject_file_index_span(neutralized, raw_title || neutralized)
    pre_title_exempt = first_title_span ? pre_title_date_and_isbn_spans(neutralized, first_title_span.begin) : []
    pre_title_exempt << usenet_span if usenet_span
    exempt_spans = merge_spans(title_spans + series_spans + extra_exempt_spans + pre_title_exempt)
    inline_offsets = inline_series_number_offsets(neutralized, active_series_spans)
    all_numbers = extract_segment_numbers(neutralized)
    last_vbr_pos = last_vbr_byte_offset(neutralized)
    non_exempt_numbers = filter_non_series_numbers(
      all_numbers,
      exempt_spans,
      inline_series_offsets: inline_offsets,
      source: neutralized,
      last_vbr_pos: last_vbr_pos
    )
    non_exempt_indices = non_exempt_numbers.each_with_object(Set.new) { |entry, set| set << entry[:index] }
    adjacent_offsets = adjacent_series_position_offsets(neutralized, active_series_spans)
    series_position_ends = series_position_end_offsets(non_exempt_numbers, adjacent_offsets)
    if neutralized.match?(SIGNED_NEGATIVE_NUMBER)
      verified_neg_spans = if expected.is_a?(Array) && expected.first == :negative
        non_exempt_numbers.filter_map do |entry|
          next unless entry[:negative] && entry[:tuple] == expected && adjacent_offsets.include?(entry[:match_start])

          signed_entry_span(neutralized, entry)
        end
      else
        []
      end
      signed_exempt = verified_neg_spans.any? ? merge_spans(exempt_spans + verified_neg_spans) : exempt_spans
      return true if signed_negative_outside_spans?(neutralized, signed_exempt, after: first_title_span&.end || 0)
    end
    observed = expected || extra_observed_positions.first
    seen_bare_bitrate = false
    accepted_quantity_indices = Set.new
    non_exempt_numbers.any? do |entry|
      if non_series_quantity_number?(neutralized, entry, all_entries: all_numbers, non_exempt_indices: non_exempt_indices, accepted_quantity_indices: accepted_quantity_indices, series_position_ends: series_position_ends, inline_series_offsets: inline_offsets, protected_spans: exempt_spans)
        accepted_quantity_indices << entry[:index]
        if entry[:frac].nil? &&
            ((BARE_AUDIO_BITRATES.include?(entry[:whole]) && !entry_followed_by_media_unit?(neutralized, entry, all_numbers)) ||
              entry_followed_by_bitrate_range?(neutralized, entry, all_numbers))
          next true if seen_bare_bitrate

          seen_bare_bitrate = true
        end
        next false
      end
      next true if entry_followed_by_media_unit?(neutralized, entry, all_numbers)
      next true if strict_bitrate_range_start?(neutralized, entry, allow_spaced_dash: !adjacent_offsets.include?(entry[:match_start]), last_vbr_pos: last_vbr_pos)

      next_start = all_numbers[entry[:index] + 1]&.dig(:span)&.begin || neutralized.bytesize
      tail = neutralized.byteslice(entry[:span].end...next_start).to_s
      next true if tail.match?(INTRA_BRACKET_TRAILING_FORBIDDEN_SEP)

      unless adjacent_offsets.include?(entry[:match_start])
        prev_end = entry[:index].positive? ? all_numbers[entry[:index] - 1][:span].end : (first_title_span&.end || 0)
        head_start = [ prev_end, first_title_span&.end || 0 ].max
        head = neutralized.byteslice(head_start...entry[:span].begin).to_s
        head_to_match = entry[:match_start] >= head_start ? neutralized.byteslice(head_start...entry[:match_start]).to_s : head
        next true if head.match?(LEADING_CONTINUATION_SEPARATOR)
        next true if tail.match?(TRAILING_CONTINUATION_SEPARATOR)
        next true if head.match?(CROSS_BRACKET_LIST_SEPARATOR)
        next true if tail.match?(TRAILING_CROSS_BRACKET_LIST_SEPARATOR)
        next true if head.match?(LEADING_FORBIDDEN_POSITION_SEPARATOR) || head_to_match.match?(LEADING_FORBIDDEN_POSITION_SEPARATOR)
      end

      next true if recorded_series_position_continues_into_range_or_list?(neutralized, entry[:span].end)

      if observed.nil?
        observed = entry[:tuple]
        false
      else
        entry[:tuple] != observed
      end
    end
  end

  def signed_entry_span(source, entry)
    start_pos = [ entry[:match_start], entry[:span].begin ].min
    if start_pos.positive?
      if source.getbyte(start_pos - 1) == 45
        start_pos -= 1
      elsif start_pos >= 3 && source.byteslice((start_pos - 3)...start_pos) == "\u2212"
        start_pos -= 3
      end
    end
    start_pos...entry[:span].end
  end

  def entry_followed_by_media_unit?(neutralized, entry, all_entries)
    next_next_entry = all_entries[entry[:index] + 2]
    tail_end = next_next_entry ? next_next_entry[:span].begin : neutralized.bytesize
    tail = neutralized.byteslice(entry[:span].end...tail_end).to_s
    tail.match?(FRACTIONAL_AUDIO_UNIT_FOLLOWER) || tail.match?(DISCRETE_MEDIA_UNIT_FOLLOWER)
  end

  def entry_followed_by_bitrate_range?(neutralized, entry, all_entries)
    next_next_entry = all_entries[entry[:index] + 2]
    tail_end = next_next_entry ? next_next_entry[:span].begin : neutralized.bytesize
    tail = neutralized.byteslice(entry[:span].end...tail_end).to_s
    tail.match?(BITRATE_RANGE_FOLLOWER)
  end

  def vbr_byte_bounds(source)
    return [ nil, nil ] unless source.match?(VBR_TOKEN)

    first_pos = nil
    last_pos = nil
    source.scan(VBR_TOKEN) do
      pos = Regexp.last_match.byteoffset(0).first
      first_pos ||= pos
      last_pos = pos
    end
    [ first_pos, last_pos ]
  end

  def last_vbr_byte_offset(source)
    vbr_byte_bounds(source).last
  end

  def strict_bitrate_range_start?(source, entry, adjacent_vbr: false, allow_spaced_dash: true, last_vbr_pos: :unset)
    return false if entry[:negative] || entry[:frac].present?

    after_span = source.byteslice(entry[:span].end, 64).to_s.scrub
    range_match = after_span.match(BITRATE_RANGE_FOLLOWER)
    return false unless range_match
    return true if range_match[:sep] == "~" || !range_match[0].match?(/\A\s+[\-\u2010-\u2015\u2212]\s+/)
    return false unless allow_spaced_dash
    return true if adjacent_vbr

    win_start = [ entry[:span].begin - 32, 0 ].max
    win_start += 1 while win_start < entry[:span].begin && (source.getbyte(win_start) & 0xC0) == 0x80
    before_span = source.byteslice(win_start...entry[:span].begin)
    return true if before_span.match?(VBR_TOKEN)

    resolved_vbr_pos = (last_vbr_pos == :unset) ? last_vbr_byte_offset(source) : last_vbr_pos
    range_end = entry[:span].end + range_match.byteoffset(0).last
    return false unless resolved_vbr_pos && resolved_vbr_pos >= range_end

    dash_pos = entry[:span].begin
    dash_pos -= 1 while dash_pos > 0 && ((b = source.getbyte(dash_pos - 1)) == 32 || (b >= 9 && b <= 13))
    dash_win_start = [ dash_pos - 96, 0 ].max
    dash_win_start += 1 while dash_win_start < dash_pos && (source.getbyte(dash_win_start) & 0xC0) == 0x80
    dash_win = source.byteslice(dash_win_start...dash_pos)
    dash_match = dash_win.match(/\s+[\-\u2010-\u2015\u2212]\s*\z/)
    return true unless dash_match

    before_dash_end = dash_win_start + dash_match.byteoffset(0).first
    before_dash_end -= 1 while before_dash_end > 0 && ((b = source.getbyte(before_dash_end - 1)) == 32 || (b >= 9 && b <= 13))
    bd_start = [ before_dash_end - 96, 0 ].max
    bd_start += 1 while bd_start < before_dash_end && (source.getbyte(bd_start) & 0xC0) == 0x80
    before_dash = source.byteslice(bd_start...before_dash_end).sub(/\s+\z/, "")
    return true if before_dash.match?(SINGLE_TRAILING_BOOK_EXTENSION) || before_dash.match?(SINGLE_TRAILING_USENET_SUFFIX)

    if (hash_match = before_dash.match(/[\(\[]\s*(?<hash>[0-9a-f]{6,40})\s*[\)\]]\z/i)) &&
        bracketed_hex_hash_token?(hash_match[:hash])
      return true
    end
    if (scene_match = before_dash.match(TRAILING_SCENE_GROUP)) && scene_match[:trailer].strip.empty?
      return true
    end

    false
  end

  def max_bitrate_range_kbps
    lossless_audio_release? ? 1411 : 512
  end

  def conversion_target_replacement(fragment)
    text = fragment.to_s
    return nil if text.empty?

    closers = compute_matching_closers(text)
    first_tail_start = nil
    last_tail_start = nil
    target_opens = Set.new
    text.scan(SOURCE_CODEC_TERMINAL_STEP) do
      step_end = Regexp.last_match.byteoffset(0).last
      first_tail_start ||= step_end
      last_tail_start = step_end
      target_opens.add(step_end) if closers.key?(step_end)
    end
    return nil unless last_tail_start

    resolved = resolve_terminal_conversion_target(text, closers, last_tail_start, target_opens)
    return resolved if resolved

    lossy = text.byteslice(first_tail_start..).scan(LOSSY_AUDIO_CODEC).join(" ")
    lossy.empty? ? nil : lossy
  end

  def resolve_terminal_conversion_target(text, closers, last_tail_start, target_opens)
    enclosing_stack = enclosing_open_stack_at(text, closers, last_tail_start)
    seg_start = last_tail_start
    seg_end = enclosing_stack.empty? ? text.bytesize : closers[enclosing_stack.last]

    trailing_ranges = []
    seg_start, seg_end = trim_ascii_whitespace_range(text, seg_start, seg_end)
    while seg_start < seg_end && (close_pos = closers[seg_start]) && close_pos < seg_end
      rest_start, rest_end = trim_ascii_whitespace_range(text, close_pos + 1, seg_end)
      trailing_ranges << (rest_start...rest_end) if rest_start < rest_end
      seg_start, seg_end = trim_ascii_whitespace_range(text, seg_start + 1, close_pos)
    end

    return nil if seg_start >= seg_end

    tail = text.byteslice(seg_start...seg_end)
    return nil unless tail.match?(/\A[[:alnum:]]/)

    codecs = tail.scan(SOURCE_CODEC_BARE_TOKEN)
    return nil unless codecs.any? && codecs.all? { |codec| codec.match?(SOURCE_CODEC_TARGET_WORD_EXACT) }

    outer_target_idx = enclosing_stack.index { |open_pos| target_opens.include?(open_pos) }
    if outer_target_idx
      (enclosing_stack.length - 1).downto(outer_target_idx) do |idx|
        inner_close = closers[enclosing_stack[idx]]
        outer_close = idx.positive? ? closers[enclosing_stack[idx - 1]] : text.bytesize
        rest_start, rest_end = trim_ascii_whitespace_range(text, inner_close + 1, outer_close)
        trailing_ranges << (rest_start...rest_end) if rest_start < rest_end
      end
    end

    trailing_ranges.each do |range|
      rest_codecs = text.byteslice(range).scan(SOURCE_CODEC_BARE_TOKEN)
      return nil unless rest_codecs.all? { |codec| codec.match?(SOURCE_CODEC_TARGET_WORD_EXACT) }

      codecs.concat(rest_codecs)
    end

    codecs.join(" ")
  end

  def compute_matching_closers(text)
    closers = {}
    stack = []
    index = 0
    limit = text.bytesize
    while index < limit
      byte = text.getbyte(index)
      if byte == 40 || byte == 91
        stack << [ byte, index ]
      elsif byte == 41 || byte == 93
        if stack.last && ((stack.last[0] == 40 && byte == 41) || (stack.last[0] == 91 && byte == 93))
          closers[stack.pop[1]] = index
        else
          stack.clear
        end
      end
      index += 1
    end
    closers
  end

  def enclosing_open_stack_at(text, closers, limit_byte)
    stack = []
    index = 0
    while index < limit_byte
      if stack.last && index == closers[stack.last]
        stack.pop
      elsif closers.key?(index)
        stack << index
      end
      index += 1
    end
    stack
  end

  def trim_ascii_whitespace_range(text, start_byte, end_byte)
    while start_byte < end_byte
      b = text.getbyte(start_byte)
      break unless b == 32 || b == 9 || b == 10 || b == 13

      start_byte += 1
    end
    while end_byte > start_byte
      b = text.getbyte(end_byte - 1)
      break unless b == 32 || b == 9 || b == 10 || b == 13

      end_byte -= 1
    end
    [ start_byte, end_byte ]
  end

  def strip_source_codec_qualifiers(text)
    return text unless text.match?(SOURCE_CODEC_TRIGGER)

    stripped = strip_bracketed_source_codec_clauses(text)
    stripped = strip_codec_qualifier_pattern(stripped, SOURCE_CODEC_PAIRED_PREFIX_QUALIFIER)
    2.times do
      next_stripped = strip_codec_qualifier_pattern(stripped, SOURCE_CODEC_QUALIFIER)
      break if next_stripped == stripped

      stripped = next_stripped
    end
    stripped
  end

  def strip_bracketed_source_codec_clauses(text)
    return text unless BRACKETED_SOURCE_CODEC_OPEN.match?(text)

    closers = compute_matching_closers(text)
    out = +""
    cursor = 0
    limit = text.bytesize
    text.scan(BRACKETED_SOURCE_CODEC_OPEN) do
      open_pos = Regexp.last_match.byteoffset(0).first
      next if open_pos < cursor

      out << text.byteslice(cursor...open_pos)
      if (close_pos = closers[open_pos])
        inner = text.byteslice((open_pos + 1)...close_pos)
        replacement = conversion_target_replacement(inner)
        out << (replacement ? " #{replacement} " : " ")
        cursor = close_pos + 1
      else
        lossy_tail = text.byteslice(open_pos...limit).scan(LOSSY_AUDIO_CODEC).join(" ")
        out << (lossy_tail.empty? ? " " : " #{lossy_tail} ")
        cursor = limit
      end
    end
    out << text.byteslice(cursor..)
    out
  end

  def strip_codec_qualifier_pattern(text, pattern)
    return text unless text.match?(SOURCE_CODEC_TRIGGER)

    windows = source_codec_trigger_windows(text)
    return text if windows.empty?

    matches = []
    windows.each do |win_start, win_end|
      slice = text.byteslice(win_start...win_end)
      next unless pattern.match?(slice)

      slice.scan(pattern) do
        ms, me = Regexp.last_match.byteoffset(0)
        matches << [ win_start + ms, win_start + me ]
      end
    end
    return text if matches.empty?

    closers = compute_matching_closers(text)
    scanner = StringScanner.new(text)
    out = +""
    cursor = 0
    limit = text.bytesize
    matches.each do |match_start, match_end|
      next if match_start < cursor

      out << text.byteslice(cursor...match_start)
      forced_unresolved = false

      if match_end < limit &&
          text.byteslice(match_start...match_end).match?(SOURCE_CODEC_STEP_DELIM_SUFFIX)
        next_byte = text.getbyte(match_end)
        if next_byte == 40 || next_byte == 91
          if (close_pos = closers[match_end])
            match_end = close_pos + 1
          else
            unclosed_start = match_end
            match_end = limit
            forced_unresolved = true
          end
        end
      end

      while !forced_unresolved && match_end < limit
        scanner.pos = match_end
        break unless scanner.skip(SOURCE_CODEC_STEP_DELIM_PREFIX)

        after_delim = scanner.pos
        break unless after_delim < limit

        next_byte = text.getbyte(after_delim)
        break unless next_byte == 40 || next_byte == 91

        if (close_pos = closers[after_delim])
          match_end = close_pos + 1
        else
          unclosed_start = after_delim
          match_end = limit
          forced_unresolved = true
        end
      end

      unless forced_unresolved
        idx = match_start
        while idx < match_end
          byte = text.getbyte(idx)
          if (byte == 40 || byte == 91) && (closers[idx].nil? || closers[idx] >= match_end)
            unclosed_start = idx
            match_end = limit
            forced_unresolved = true
            break
          end
          idx += 1
        end
      end

      if forced_unresolved
        lossy_start = unclosed_start
        if unclosed_start > match_start && (first_step = text.byteslice(match_start...unclosed_start).match(SOURCE_CODEC_TERMINAL_STEP))
          lossy_start = match_start + first_step.byteoffset(0).last
        end
        lossy_tail = text.byteslice(lossy_start...limit).scan(LOSSY_AUDIO_CODEC).join(" ")
        out << (lossy_tail.empty? ? " " : " #{lossy_tail} ")
      else
        replacement = conversion_target_replacement(text.byteslice(match_start...match_end))
        out << (replacement ? " #{replacement} " : " ")
      end
      cursor = match_end
    end
    out << text.byteslice(cursor..)
    out
  end

  def source_codec_trigger_windows(text, radius: 256)
    limit = text.bytesize
    windows = []
    text.scan(SOURCE_CODEC_TRIGGER) do
      ts, te = Regexp.last_match.byteoffset(0)
      ws = [ ts - radius, 0 ].max
      if ws.positive?
        ws += 1 while ws < ts && (text.getbyte(ws) & 0xC0) == 0x80
        prev_byte = text.getbyte(ws - 1)
        unless prev_byte < 128 && !ascii_alnum_byte?(prev_byte)
          while ws < ts
            byte = text.getbyte(ws)
            break if byte < 128 && !ascii_alnum_byte?(byte)

            ws += 1
            ws += 1 while ws < ts && (text.getbyte(ws) & 0xC0) == 0x80
          end
        end
      end
      we = [ te + radius, limit ].min
      we += 1 while we < limit && (text.getbyte(we) & 0xC0) == 0x80
      if windows.last && ws <= windows.last[1]
        windows.last[1] = [ windows.last[1], we ].max
      else
        windows << [ ws, we ]
      end
    end
    windows
  end

  def ascii_alnum_byte?(byte)
    (byte >= 48 && byte <= 57) || (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122)
  end

  def lossless_audio_release?
    return @lossless_audio_release unless @lossless_audio_release.nil?

    raw = @search_result.title.to_s.scrub.unicode_normalize(:nfkc)
    outside_title = strip_source_codec_qualifiers(mask_spans_in_slice(raw, merge_spans(phrase_spans_for_phrases(raw, book_title_variant_span_phrases)), offset: 0))
    @lossless_audio_release = if outside_title.match?(ALAC_AUDIO_CODEC)
      !outside_title.match?(NON_M4A_LOSSY_AUDIO_CODEC)
    elsif outside_title.match?(LOSSLESS_AUDIO_CODEC)
      !outside_title.match?(LOSSY_AUDIO_CODEC)
    else
      false
    end
  end

  def valid_bitrate_range?(lower, upper)
    max_kbps = max_bitrate_range_kbps
    lower.between?(16, max_kbps) && upper.between?(16, max_kbps) && lower < upper
  end

  def series_position_end_offsets(entries, adjacent_offsets)
    return EMPTY_SET if adjacent_offsets.empty?

    ends = Set.new
    entries.each do |entry|
      ends << entry[:span].end if adjacent_offsets.include?(entry[:match_start])
    end
    ends
  end

  def non_series_quantity_number?(neutralized, entry, all_entries:, non_exempt_indices: nil, accepted_quantity_indices: nil, series_position_ends: EMPTY_SET, inline_series_offsets: EMPTY_SET, adjacent_codec_before: false, adjacent_codec_after: false, adjacent_vbr: false, protected_spans: nil)
    return false if entry[:explicit_sequence] || entry[:preceded_by_unit] || entry[:negative]
    return false if entry[:comma_frac] && inline_series_offsets.include?(entry[:match_start])
    return true if entry[:frac].nil? && valid_isbn_digits?(entry[:whole])

    idx = entry[:index]
    prev_entry = idx.positive? ? all_entries[idx - 1] : nil
    next_next_entry = all_entries[idx + 2]
    tail_end = next_next_entry ? next_next_entry[:span].begin : neutralized.bytesize
    tail = neutralized.byteslice(entry[:span].end...tail_end).to_s

    if prev_entry
      between = neutralized.byteslice(prev_entry[:span].end...entry[:span].begin).to_s
      prev_prev_end = idx >= 2 ? all_entries[idx - 2][:span].end : 0
      before_prev = neutralized.byteslice(prev_prev_end...prev_entry[:span].begin).to_s
      bracketed_prev = before_prev.match?(BRACKETED_NUMBER_OPEN) && between.match?(QUANTITY_BRACKETED_BETWEEN)
      if bracketed_prev || between.match?(QUANTITY_RANGE_BETWEEN)
        same_standalone_bracket = before_prev.match?(SERIES_STANDALONE_BRACKET_OPEN) && !between.match?(/[\)\]]/)
        verified_series_start = series_position_ends.include?(prev_entry[:span].end) &&
          !same_standalone_bracket &&
          (!between.match?(QUANTITY_RANGE_SEPARATOR_ONLY) ||
            (!entry[:negative] &&
              ((between.match?(/\A\s+[\-\u2010-\u2015\u2212]\s+\z/) &&
                entry[:frac].nil? &&
                tail.match?(/\A[\s._\-\u2010-\u2015\u2212]*(?:kbps|kb\/s)(?![[:alnum:]])/i)) ||
                (between.match?(/\A\s+and\s+\z/i) &&
                  (tail.match?(FRACTIONAL_AUDIO_UNIT_FOLLOWER) ||
                    (entry[:frac].nil? && BARE_AUDIO_BITRATES.include?(entry[:whole]) &&
                      (fmt = tail.match(active_audio_format_follower)) && !fmt[0].match?(/[\(\[\)\]]/)))))))
        prev_accepted_quantity = bracketed_prev &&
          accepted_quantity_indices&.include?(prev_entry[:index]) &&
          (!between.match?(QUANTITY_RANGE_SEPARATOR_ONLY) ||
            (!entry[:negative] && entry[:frac].nil? && BARE_AUDIO_BITRATES.include?(entry[:whole]) &&
              !series_position_ends.include?(entry[:span].end) && tail.match?(active_audio_format_follower)))
        bitrate_range_upper = audiobook_bitrate_range_allowed? &&
          !entry[:negative] &&
          entry[:frac].nil? &&
          between.match?(/\A\s*[\-\u2010-\u2015\u2212~]\s*\z/) &&
          accepted_quantity_indices&.include?(prev_entry[:index]) &&
          valid_bitrate_range?(prev_entry[:whole].to_i, entry[:whole].to_i) &&
          tail.match?(/\A[\s._\-\u2010-\u2015\u2212]*(?:kbps|kb\/s)(?![[:alnum:]])/i)
        is_exempt_prev = (non_exempt_indices && !non_exempt_indices.include?(prev_entry[:index])) ||
          prev_accepted_quantity ||
          bitrate_range_upper ||
          (prev_entry[:decimal] && prev_entry[:frac].nil? &&
            (prev_entry[:whole].match?(PUBLICATION_YEAR_TOKEN) || valid_isbn_digits?(prev_entry[:whole])))
        return false unless is_exempt_prev || verified_series_start
      end
    end

    return true if tail.match?(FRACTIONAL_AUDIO_UNIT_FOLLOWER)
    return true if entry[:frac].nil? && tail.match?(DISCRETE_MEDIA_UNIT_FOLLOWER)

    if audiobook_bitrate_range_allowed? && !entry[:negative] && entry[:frac].nil? && !series_position_ends.include?(entry[:span].end) &&
        (range_match = tail.match(BITRATE_RANGE_FOLLOWER))
      win_start = [ entry[:span].begin - 32, 0 ].max
      win_start += 1 while win_start < entry[:span].begin && (neutralized.getbyte(win_start) & 0xC0) == 0x80
      raw_before = neutralized.byteslice(win_start...entry[:span].begin)
      before_entry = protected_spans ? mask_spans_in_slice(raw_before, protected_spans, offset: win_start) : raw_before
      return false if before_entry.match?(BITRATE_SEQUENCE_PRECEDER)

      lower = entry[:whole].to_i
      upper = TitleKey.normalize_decimal_digits(range_match[:upper]).to_i
      return valid_bitrate_range?(lower, upper)
    end

    if !entry[:negative] && entry[:frac].nil? && BARE_AUDIO_BITRATES.include?(entry[:whole])
      prev_end = prev_entry ? prev_entry[:span].end : 0
      head = neutralized.byteslice(prev_end...entry[:span].begin).to_s
      fmt_match = tail.match(active_audio_format_follower)
      series_pos_block = series_position_ends.include?(entry[:span].end)
      if fmt_match && !fmt_match[0].match?(/[\(\[\)\]]/) &&
          (!series_pos_block || head.match?(/[\)\]]\s*[\(\[]?\s*\z/))
        after_fmt = tail.byteslice(fmt_match.byteoffset(0).last..).to_s
        return false if head.match?(INTRA_TAG_LEADING_CONTINUATION) && !in_tag_nonnumeric_pipe_side?(head, side: :leading)
        return false if after_fmt.match?(INTRA_TAG_TRAILING_CONTINUATION) && !in_tag_nonnumeric_pipe_side?(after_fmt, side: :trailing)

        return true
      end

      return false if series_pos_block

      prec_match = head.match(active_audio_format_preceder)
      if prec_match && !prec_match[0].match?(/[\(\[\)\]]/)
        before_prec = head.byteslice(0...prec_match.byteoffset(0).first).to_s
        return false if before_prec.match?(INTRA_TAG_LEADING_CONTINUATION) && !in_tag_nonnumeric_pipe_side?(before_prec, side: :leading)
        return false if tail.match?(INTRA_TAG_TRAILING_CONTINUATION) && !in_tag_nonnumeric_pipe_side?(tail, side: :trailing)

        return true
      end

      return false if tail.match?(INTRA_TAG_TRAILING_CONTINUATION)
      return false if head.match?(LEADING_CONTINUATION_SEPARATOR)
      return false if tail.match?(TRAILING_CONTINUATION_SEPARATOR)
      return false if head.match?(CROSS_BRACKET_LIST_SEPARATOR)
      return false if tail.match?(TRAILING_CROSS_BRACKET_LIST_SEPARATOR)
      prec_slash_bracket = prec_match && prec_match[0].match?(/[\/\u2215\u2044\u2571\u29F8][\s._\-\u2010-\u2015\u2212]*[\(\[]/)
      return true if fmt_match || (prec_match && !prec_slash_bracket)
      codec_head_start = prev_end
      if protected_spans&.any?
        span_idx = protected_spans.bsearch_index { |span| span.end > entry[:span].begin }
        last_protected = span_idx ? (span_idx.positive? ? protected_spans[span_idx - 1] : nil) : protected_spans.last
        codec_head_start = last_protected.end if last_protected && last_protected.end > codec_head_start
      end
      return true if codec_head_start < entry[:span].begin &&
        preceding_codec_in_gap?(neutralized.byteslice(codec_head_start...entry[:span].begin))
      return true if adjacent_codec_before && idx.zero? && neutralized.byteslice(0...entry[:span].begin).match?(/\A[\s\(\[]*\z/)
      return true if adjacent_codec_after && idx == all_entries.length - 1 && neutralized.byteslice(entry[:span].end..).match?(/\A[\s\)\]]*\z/)
    end

    false
  end

  def in_tag_nonnumeric_pipe_side?(slice, side:)
    if side == :trailing
      return false unless slice.match?(INTRA_TAG_TRAILING_PIPE)

      match = slice.match(/\A([^\(\[\)\]]*)[\)\]]/)
      return false unless match

      inner = match[1]
      !inner.match?(/\p{Nd}/) &&
        !inner.match?(/[&+~→×\u2715\u2716\u2A2F\u2795]/) &&
        inner.sub(INTRA_TAG_TRAILING_PIPE, "").match?(/\p{L}/)
    else
      return false unless slice.match?(INTRA_TAG_LEADING_PIPE)

      match = slice.match(/[\(\[]([^\(\[\)\]]*)\z/)
      return false unless match

      inner = match[1]
      !inner.match?(/\p{Nd}/) &&
        !inner.match?(/[&+~→×\u2715\u2716\u2A2F\u2795]/) &&
        inner.sub(INTRA_TAG_LEADING_PIPE, "").match?(/\p{L}/)
    end
  end

  def valid_isbn_digits?(digits)
    normalized = digits.to_s.upcase
    if normalized.length == 13
      return false unless normalized.match?(/\A97[89]\d{10}\z/)

      sum = 0
      normalized.each_byte.with_index do |byte, index|
        digit = byte - 48
        sum += index.even? ? digit : digit * 3
      end
      (sum % 10).zero?
    elsif normalized.length == 10
      return false unless normalized.match?(/\A\d{9}[\dX]\z/)
      return false if normalized.start_with?("0000")

      sum = 0
      normalized.each_byte.with_index do |byte, index|
        value = byte == 88 ? 10 : byte - 48
        sum += value * (10 - index)
      end
      (sum % 11).zero?
    else
      false
    end
  end

  def expanded_recorded_series_phrases
    return [] if @book.series.blank?

    series_phrases = []
    base_series_phrases = series_phrase_lists
    series_phrases.concat(base_series_phrases)
    base_series_phrases.each do |phrase|
      next if phrase.empty? || %w[a an the].include?(phrase.first)

      %w[the a an].each { |article| series_phrases << [ article, *phrase ] }
    end
    series_phrases.sort_by { |phrase| -phrase.length }.uniq
  end

  def mask_spans_in_slice(slice, sorted_spans, offset:)
    return slice if slice.empty? || sorted_spans.empty?

    start_index = sorted_spans.bsearch_index { |span| span.end > offset }
    return slice unless start_index

    masked = +""
    cursor = 0
    index = start_index
    while index < sorted_spans.length
      span = sorted_spans[index]
      index += 1
      rel_start = [ span.begin - offset, 0 ].max
      rel_end = [ span.end - offset, slice.bytesize ].min
      break if rel_start >= slice.bytesize
      next if rel_end <= cursor

      masked << slice.byteslice(cursor...rel_start) if rel_start > cursor
      masked << " "
      cursor = rel_end
    end
    return slice if cursor.zero?

    masked << slice.byteslice(cursor..) if cursor < slice.bytesize
    masked
  end

  def trailer_covered_positions(phrase_form, sorted_metadata_phrases)
    trailer_tokens = phrase_form.tokens
    boundaries = phrase_form.boundaries
    covered = Array.new(trailer_tokens.length, false)
    return covered unless sorted_metadata_phrases.any? && trailer_tokens.any?

    sorted_metadata_phrases.each do |phrase|
      next if phrase.empty? || phrase.length > trailer_tokens.length

      prefix_covered = Array.new(trailer_tokens.length + 1, 0)
      trailer_tokens.length.times { |i| prefix_covered[i + 1] = prefix_covered[i] + (covered[i] ? 1 : 0) }
      lps = kmp_prefix_table(phrase)
      matched = 0
      last_fill_end = 0
      trailer_tokens.each_with_index do |token, index|
        matched = lps[matched - 1] while matched.positive? && token != phrase[matched]
        matched += 1 if token == phrase[matched]
        next unless matched == phrase.length

        start_index = index - phrase.length + 1
        if start_index >= last_fill_end &&
            boundaries.include?(start_index) &&
            boundaries.include?(index + 1) &&
            prefix_covered[index + 1] == prefix_covered[start_index]
          covered.fill(true, start_index, phrase.length)
          last_fill_end = index + 1
        end
        matched = lps[matched - 1]
      end
    end
    covered
  end

  def metadata_only_trailer_form?(phrase_form, sorted_metadata_phrases, sorted_series_phrases, non_series_numbers: [], allowed_quantity_tokens: EMPTY_SET, expected_series_position: nil, inherited_series: false)
    trailer_tokens = phrase_form.tokens
    covered = trailer_covered_positions(phrase_form, sorted_metadata_phrases)
    series_covered = inherited_series || (sorted_series_phrases.any? && trailer_covered_positions(phrase_form, sorted_series_phrases).any?)
    0.upto(trailer_tokens.length - 2) do |index|
      next if covered[index] && covered[index + 1]

      pair = trailer_tokens[index, 2]
      return false if DISQUALIFYING_PHRASES.include?(pair) ||
        disqualifying_word?(pair.join, active_explicit_narrator_disqualifying_words)
    end
    return false if has_uncovered_collection_phrase?(trailer_tokens, covered)
    unless non_series_numbers.empty?
      valid_numbers = non_series_numbers.all? do |entry|
        series_covered && (expected_series_position.nil? || entry[:tuple] == expected_series_position)
      end
      return false unless valid_numbers
    end
    has_substantive_metadata = trailer_tokens.empty?
    trailer_tokens.each_with_index.all? do |token, index|
      if covered[index]
        has_substantive_metadata = true
        true
      elsif %w[abridged abr].include?(token)
        false
      elsif token == "volume"
        if series_covered
          has_substantive_metadata = true
          true
        else
          false
        end
      elsif token.match?(/\A\d+\z/)
        if series_covered || token.match?(PUBLICATION_YEAR_TOKEN) || allowed_quantity_tokens.include?(token)
          has_substantive_metadata = true
          true
        else
          false
        end
      elsif (token.match?(/\A\d+kbps\z/) || ignorable_release_tokens.include?(token)) &&
          !non_comic_format_token?(trailer_tokens, covered, index) &&
          !numbered_partial_chapter_token?(trailer_tokens, covered, index)
        has_substantive_metadata = true
        true
      else
        RELEASE_STOPWORDS.include?(token)
      end
    end && has_substantive_metadata
  end

  def strip_trailing_wrapper_prefix(prefix, allow_scene_group_prefix:, sorted_spans:, first_title_end:)
    cleaned, stripped_wrapper, _audio_ext, collected_trailer, peeled_usenet = peel_trailing_suffix(prefix, sorted_spans, first_title_end)
    cleaned = "#{cleaned} #{collected_trailer}" if stripped_wrapper && !collected_trailer.empty?
    cleaned = prefix unless stripped_wrapper
    return cleaned unless allow_scene_group_prefix || stripped_wrapper

    cleaned.sub(TRAILING_SCENE_GROUP) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(:group)
      span = span_start...span_end
      format_prefix = match[:group].sub(SCENE_GROUP_NAME_SUFFIX, "")
      audio_fmt = format_prefix.match(AUDIO_FORMAT_TOKEN)&.[](:audio)&.downcase
      allow_audio_chaptered = audio_fmt.present? && !peeled_usenet && (@parsed[:format] == :audiobook || @book.audiobook?)
      if span_start < first_title_end ||
          sorted_spans.any? { |protected_span| spans_overlap?(span, protected_span) } ||
          !match[:trailer].match?(WRAPPED_PREFIX_SCENE_TRAILER) ||
          disqualifying_scene_group?(match[:group_name], allow_audio_chaptered: allow_audio_chaptered)
        match[0]
      else
        " #{match[:trailer]}"
      end
    end
  end

  def bare_narrator_gap_clean?(gap_slice)
    return false if gap_slice.match?(CONTINUATION_SYMBOLS_PATTERN) || gap_slice.include?(";")

    normalized_gap = gap_slice.gsub(UNABRIDGED_SPLIT_PREFIX, "un")
    normalized_gap.scan(/[[:alnum:]]+/) do |token|
      downcased = token.downcase
      return false if %w[abridged abr].include?(downcased)
      return false unless downcased.match?(/\A\d+(?:kbps)?\z/) || ignorable_release_tokens.include?(downcased)
    end
    true
  end

  def strip_bracketed_narrator_credits(source, legacy: false, allow_legacy_narrator_words: false)
    normalized_for_abridgment = normalize_split_unabridged_outside_title(source)
    allow_full_cast = !legacy &&
      (@parsed[:format] == :audiobook || @book.audiobook?) &&
      normalized_for_abridgment.match?(/\b(?:unabridged|unabr)\b/i) &&
      !explicitly_abridged_release?(source)
    pattern = legacy ? LEGACY_BRACKETED_NARRATOR_CREDIT : BRACKETED_NARRATOR_CREDIT
    gsub_outside_spans(source, pattern) do |match|
      if allow_legacy_narrator_words
        words = match[:names].to_s.downcase.scan(/[[:alpha:]]+/)
        words.any? && words.none? { |word| NON_NARRATOR_CREDIT_WORDS.include?(word) } ? stripped_bracket_replacement(source, *match.byteoffset(0)) : match[0]
      else
        plausible_narrator_credit_names?(match[:names], allow_full_cast: allow_full_cast) ? stripped_bracket_replacement(source, *match.byteoffset(0)) : match[0]
      end
    end
  end

  def plausible_narrator_credit_names?(names, allow_full_cast: false)
    raw_tokens = names.to_s.split
    segments = split_narrator_segments(names.to_s)
    max_segments = raw_tokens.length <= 6 ? 3 : 2
    return false unless segments.length.between?(1, max_segments)

    disallowed = active_explicit_narrator_disqualifying_words
    allowed_phrases = allow_full_cast ? FULL_CAST_PHRASES : EMPTY_SET
    disallowed = disallowed - FULL_CAST_COMPACT_WORDS if allow_full_cast
    if segments.length > 1
      corroborated_flags = segments.map do |segment|
        stripped_seg = segment.sub(/\s+(?:unabridged|unabr\.?)\z/i, "")
        author_matches_segment?(stripped_seg) || narrator_matches_segment_with_suffix?(stripped_seg)
      end
      all_corroborated = corroborated_flags.all?
      unless all_corroborated
        all_real_initialed = segments.all? do |segment|
          segment.split.any? { |token| real_person_initial_token?(token) }
        end
        unless all_real_initialed
          allow_legacy_partial = raw_tokens.length <= 6 &&
            corroborated_flags.any? &&
            corroborated_narrator_entries.last.size <= 1 &&
            legacy_narrator_eligible_on_base?
          return false unless allow_legacy_partial
        end
      end
    end
    return false unless segments.all? do |segment|
      valid_narrator_credit_segment?(
        segment,
        multi_segment: segments.length > 1,
        disallowed: disallowed,
        allow_full_cast: allow_full_cast
      )
    end

    words = names.to_s.downcase.scan(/[[:alpha:]]+/)
    joined_tokens = raw_tokens.map { |token| token.downcase.delete("-\u200D") }
    words.any? &&
      !contains_sequence_marker?(names.to_s, raw_tokens, words) &&
      !contains_disqualifying_phrase?(words, disallowed, allowed_phrases: allowed_phrases) &&
      joined_tokens.none? { |token| disqualifying_word?(token, disallowed) } &&
      raw_tokens.none? { |token| disqualifying_raw_token?(token, disallowed, allowed_phrases: allowed_phrases) } &&
      words.none? { |word| disqualifying_word?(word, disallowed) }
  end

  def split_narrator_segments(names)
    names.split(NARRATOR_CONJUNCTION).flat_map do |segment|
      trimmed = segment.strip
      if trimmed.match?(/[[:alpha:]]{2}[\s._-]+(?-i:y|e)[\s._-]+[[:alpha:]]{2}/)
        parts = []
        cursor = 0
        trimmed.scan(/[[:alpha:]]{2}([\s._-]+(?-i:y|e)[\s._-]+)[[:alpha:]]{2}/) do
          m = Regexp.last_match
          sep_start, sep_end = m.byteoffset(1)
          parts << trimmed.byteslice(cursor...sep_start).strip
          cursor = sep_end
        end
        parts << trimmed.byteslice(cursor..).strip
        parts
      else
        [ trimmed ]
      end
    end
  end

  def valid_narrator_credit_segment?(segment, multi_segment:, disallowed:, allow_full_cast: false)
    tokens = segment.split
    return false if tokens.empty?
    return true if author_matches_segment?(segment) || narrator_matches_segment_with_suffix?(segment)
    return true if (@parsed[:format] == :audiobook || @book.audiobook?) &&
      @book.author.present? &&
      segment.downcase.match?(READ_BY_AUTHOR_SEGMENT)
    return true if allow_full_cast && segment.downcase.match?(/\A(?:(?:a|the)\s+)?full\s*cast\z/)

    valid_explicit_narrator_segment?(tokens, disallowed: disallowed, max_tokens: multi_segment ? 5 : 6)
  end

  def valid_explicit_narrator_segment?(tokens, disallowed:, max_tokens: 5)
    return false unless tokens.length.between?(1, max_tokens)

    effective_tokens = if tokens.length >= 2 && %w[unabridged unabr].include?(tokens.last.downcase.delete_suffix("."))
      tokens[0...-1]
    else
      tokens
    end
    base_tokens = strip_terminal_narrator_suffix_tokens(effective_tokens)
    return false if collection_phrase_segment?(effective_tokens)
    return false if explicit_narrator_has_work_intro_verb?(base_tokens)
    return false if explicit_narrator_has_known_narrator_prefix_with_extra?(base_tokens)
    return plausible_explicit_mononym_token?(effective_tokens.first, disallowed: disallowed) if effective_tokens.length == 1

    non_initial_count = 0
    non_initial_parts = 0
    leading_article = false
    valid = effective_tokens.each_with_index.all? do |token, index|
      downcased = token.downcase
      next true if index.positive? && index < effective_tokens.length - 1 && NAME_PARTICLES.include?(downcased)
      if index.zero? && downcased == "an" && effective_tokens.length == 2
        leading_article = true
        next true
      end
      if initial_name_token?(token, require_title_case: false)
        leading_article = true if index.zero? && downcased == "a"
        next true
      end
      if index.zero?
        first_parts = token.split(/[-.'’‘]+/).reject(&:empty?)
        if first_parts.length >= 2
          head = first_parts.first.downcase
          next false if %w[the of for with from to by in on at as or].include?(head)

          if %w[a an].include?(head)
            tail_parts = first_parts.drop(1).sum do |segment|
              segment.length == 1 ? 0 : explicit_name_part_count(segment)
            end
            if tail_parts.positive?
              leading_article = true
              non_initial_count += 1
              non_initial_parts += tail_parts
              next plausible_explicit_name_part?(token, disallowed: disallowed)
            end
          end
        end
      end

      non_initial_count += 1
      non_initial_parts += explicit_name_part_count(token)
      plausible_explicit_name_part?(token, disallowed: disallowed)
    end
    valid && non_initial_count.between?(1, max_tokens) && !(leading_article && non_initial_parts >= 2)
  end

  def explicit_name_part_count(token)
    token.split(/[-.]+/).reject(&:empty?).sum do |segment|
      pieces = segment.split(/['’‘]+/).reject(&:empty?)
      multi_letter_pieces = pieces.count { |piece| piece.length >= 2 }
      multi_letter_pieces >= 2 ? multi_letter_pieces : 1
    end
  end

  def plausible_explicit_mononym_token?(token, disallowed:)
    joined = token.downcase.gsub(SEQUENCE_TOKEN_PUNCTUATION, "")
    return false if joined.length < 2

    parts = token.split(/[-.'’‘]+/).reject(&:empty?)
    if parts.length >= 2
      first = parts.first.downcase
      return false if %w[the of for with from to by in on at as or].include?(first)

      if %w[a an].include?(first)
        tail_parts = parts.drop(1).sum do |segment|
          segment.length == 1 ? 0 : explicit_name_part_count(segment)
        end
        return false if tail_parts >= 2
      end
    end

    plausible_explicit_name_part?(token, disallowed: disallowed)
  end

  def narrator_matches_segment_with_suffix?(segment)
    return true if narrator_matches_segment?(segment)

    tokens = segment.to_s.split
    base_tokens = strip_terminal_narrator_suffix_tokens(tokens)
    base_tokens.length < tokens.length && narrator_matches_segment?(base_tokens.join(" "))
  end

  def strip_terminal_narrator_suffix_tokens(tokens)
    end_idx = tokens.length
    while end_idx >= 3 && tokens[end_idx - 1].match?(NARRATOR_TERMINAL_SUFFIX_PATTERN)
      end_idx -= 1
    end
    end_idx == tokens.length ? tokens : tokens[0...end_idx]
  end

  def explicit_narrator_has_work_intro_verb?(tokens)
    return false if tokens.empty?

    last_tok_idx = tokens.length - 1
    all_lower_tokens = tokens.all? { |t| t == t.downcase }
    tokens.each_with_index.any? do |token, tok_idx|
      hyphenated = token.include?("-")
      pieces = token.scan(/[[:alpha:]]+/)
      next false if pieces.empty?

      if hyphenated && pieces.length == 2 && %w[sang sung].include?(pieces.first.downcase)
        korean_hyphen_case =
          (pieces.first.match?(/\A[[:upper:]][[:lower:]]+\z/) &&
            (pieces[1].match?(/\A[[:upper:]][[:lower:]]+\z/) || pieces[1].match?(/\A[[:lower:]]+\z/))) ||
          pieces.all? { |w| w.match?(/\A[[:upper:]]+\z/) } ||
          (all_lower_tokens && pieces.all? { |w| w.match?(/\A[[:lower:]]+\z/) })
        next false if korean_hyphen_case
      end

      pieces.each_with_index.any? do |piece, piece_idx|
        down = piece.downcase
        is_first = tok_idx.zero? && piece_idx.zero?
        is_last = tok_idx == last_tok_idx && piece_idx == pieces.length - 1
        if NARRATOR_WORK_INTRO_VERBS.include?(down)
          !(is_last && !(is_first && is_last) && NARRATOR_SURNAME_VERBS.include?(down))
        elsif NARRATOR_AMBIGUOUS_CLAUSE_VERBS.include?(down)
          next false if is_first || is_last

          if %w[sang sung].include?(down)
            (piece == down && !all_lower_tokens) || hyphenated || tok_idx >= 2 || (tok_idx == 1 && tokens.length >= 4)
          else
            true
          end
        else
          false
        end
      end
    end
  end

  def corroborated_narrator_prefix_trie
    @corroborated_narrator_prefix_trie ||= begin
      root = {}
      corroborated_narrator_exact_token_set.each do |phrase|
        next if phrase.empty?

        node = root
        phrase.each { |tok| node = (node[tok] ||= {}) }
        node[:_end] = true
      end
      root
    end
  end

  def corroborated_narrator_has_hyphenated_surname?
    @corroborated_narrator_has_hyphenated_surname ||= corroborated_narrator_names.any? do |name|
      name.match?(/[\-\u2010\u2011]/)
    end
  end

  def explicit_narrator_has_known_narrator_prefix_with_extra?(base_tokens)
    trie = corroborated_narrator_prefix_trie
    _, abbr_keys = corroborated_narrator_index
    return false if trie.empty? && abbr_keys.empty?

    joined = base_tokens.join(" ")
    if trie.any?
      canonical_tokens = TitleKey.new(joined).canonical.split
      if canonical_tokens.length >= 2
        node = trie
        last_idx = canonical_tokens.length - 1
        canonical_tokens.each_with_index do |tok, idx|
          break if idx >= last_idx

          node = node[tok]
          break unless node
          return true if node[:_end]
        end
      end
    end

    if abbr_keys.any?
      if base_tokens.length >= 3
        max_tok_len = [ base_tokens.length - 1, 5 ].min
        (2..max_tok_len).each do |prefix_len|
          prefix_tokens = normalized_person_name_tokens(base_tokens[0...prefix_len].join(" "))
          next if prefix_tokens.length < 2

          return true if narrator_abbreviation_lookup_keys(prefix_tokens).any? { |key| abbr_keys.include?(key) }
        end
      end

      if joined.include?(".")
        dot_scanner = StringScanner.new(joined)
        dot_words = []
        while dot_words.length < 7 && dot_scanner.scan_until(/[\p{L}\p{M}]+(?:['’‘\u201B\u2032\u02BB\u02BC\-\u2010\u2011][\p{L}\p{M}]+)*/)
          dot_words << dot_scanner.matched
        end
        if dot_words.length >= 3
          max_dot_len = [ dot_words.length - 1, 5 ].min
          (2..max_dot_len).each do |prefix_len|
            prefix_tokens = normalized_person_name_tokens(dot_words[0...prefix_len].join(" "))
            next if prefix_tokens.length < 2

            return true if narrator_abbreviation_lookup_keys(prefix_tokens).any? { |key| abbr_keys.include?(key) }
          end
        end
      end

      if joined.match?(/[.\-\u2010\u2011]/)
        scanner = StringScanner.new(joined)
        first_words = []
        hyphen_after = []
        while first_words.length < 7 && scanner.scan_until(/[\p{L}\p{M}]+(?:['’‘\u201B\u2032\u02BB\u02BC][\p{L}\p{M}]+)*/)
          first_words << scanner.matched
          next_slice = joined.byteslice(scanner.pos, 3)
          hyphen_after << (next_slice&.match?(/\A[\-\u2010\u2011]/) == true)
        end
        if first_words.length >= 3
          check_hyphen_surname = corroborated_narrator_has_hyphenated_surname?
          max_len = [ first_words.length - 1, 5 ].min
          (2..max_len).each do |prefix_len|
            prefix_tokens = normalized_person_name_tokens(first_words[0...prefix_len].join(" "))
            if prefix_tokens.length >= 2 && narrator_abbreviation_lookup_keys(prefix_tokens).any? { |key| abbr_keys.include?(key) }
              return true
            end

            next unless check_hyphen_surname

            surname_end = prefix_len - 1
            while hyphen_after[surname_end] && surname_end + 1 < first_words.length - 1 && (surname_end - (prefix_len - 1)) < 2
              surname_end += 1
              joined_surname = first_words[(prefix_len - 1)..surname_end].join("-")
              hyphen_prefix_tokens = normalized_person_name_tokens((first_words[0...(prefix_len - 1)] + [ joined_surname ]).join(" "))
              next if hyphen_prefix_tokens.length < 2

              return true if narrator_abbreviation_lookup_keys(hyphen_prefix_tokens).any? { |key| abbr_keys.include?(key) }
            end
          end
        end
      end
    end

    false
  end

  def plausible_explicit_name_part?(token, disallowed:)
    joined = token.downcase.gsub(SEQUENCE_TOKEN_PUNCTUATION, "")
    return false if joined.empty?
    return false if disqualifying_word?(joined, disallowed) ||
      compact_sequence_marker_token?(joined) ||
      RELEASE_STOPWORDS.include?(joined) ||
      EXPLICIT_NARRATOR_NOISE_WORDS.include?(joined) ||
      SEQUENCE_MARKER_WORDS_SET.include?(joined)

    words = token.downcase.scan(/[[:alpha:]]+/)
    words.any? && words.none? do |part|
      part.length >= 2 && (
        disqualifying_word?(part, disallowed) ||
          compact_sequence_marker_token?(part) ||
          EXPLICIT_NARRATOR_NOISE_WORDS.include?(part) ||
          SEQUENCE_MARKER_WORDS_SET.include?(part)
      )
    end
  end

  def real_person_initial_token?(token)
    return true if initialed_surname_token(token, require_title_case: false).present?
    return true if token.match?(/\A(?:[[:alpha:]]\.){1,3}[[:alpha:]]?\z/)

    token.match?(/\A[B-Z]\z/)
  end

  def narrator_matches_segment?(segment)
    token_set = corroborated_narrator_exact_token_set
    return false if token_set.empty?

    tokens = TitleKey.new(segment).canonical.split
    tokens.any? && token_set.include?(tokens)
  end

  def corroborated_narrator_exact_token_set
    @corroborated_narrator_exact_token_set ||= begin
      exact_names, individual_names = corroborated_narrator_entries
      (exact_names + individual_names).uniq.each_with_object(Set.new) do |name, set|
        phrase_lists_for(name).each { |phrase| set.add(phrase) }
      end
    end
  end

  def active_explicit_narrator_disqualifying_words
    return EXPLICIT_NARRATOR_DISQUALIFYING_WORDS if @book.comicbook?

    @active_explicit_narrator_disqualifying_words ||= EXPLICIT_NARRATOR_DISQUALIFYING_WORDS | NON_COMIC_DISQUALIFYING_WORDS
  end

  def strip_bracketed_hex_hashes(source)
    gsub_outside_spans(source, BRACKETED_HEX_HASH) do |match|
      bracketed_hex_hash_token?(match[:hash]) ? stripped_bracket_replacement(source, *match.byteoffset(0)) : match[0]
    end
  end

  def bracketed_hex_hash_token?(hash)
    return false if compact_sequence_marker_token?(hash) ||
      disqualifying_word?(hash.downcase, active_scene_group_disqualifying_words)

    if hash.match?(/\d/) && hash.match?(/[a-f]/i)
      true
    elsif STANDARD_CHECKSUM_LENGTHS.include?(hash.length)
      !hash.match?(/\A0{4,}/) && hash.downcase.chars.uniq.length >= 2
    else
      false
    end
  end

  def strip_bracketed_illustrator_credits(source)
    vetoed = false
    cleaned = gsub_outside_spans(source, BRACKETED_ILLUSTRATOR_CREDIT) do |match|
      cont_status = author_continuation_status_at(source, match.byteoffset(0).last, allow_leading_separators: true)
      if cont_status == :overcap || (cont_status == :author && !author_matches_segment?(match[:names].to_s.strip))
        vetoed = true
        next match[0]
      end
      plausible_illustrator_credit_names?(match[:names]) ? stripped_bracket_replacement(source, *match.byteoffset(0)) : match[0]
    end
    cleaned = gsub_outside_spans(cleaned, /[\(\[][^\(\[\)\]]+[\)\]]/) do |tag_match|
      tag = tag_match[0]
      next tag unless tag.match?(/(?:illustrated|illus\.?)\s+by\s+/i)

      cont_status = author_continuation_status_at(cleaned, tag_match.byteoffset(0).last, allow_leading_separators: true)
      replaced_tag, tag_vetoed = strip_inline_illustrator_credit_in_tag(
        tag,
        external_author_continuation_status: cont_status
      )
      vetoed ||= tag_vetoed
      replaced_tag
    end
    if cleaned.match?(/(?:illustrated|illus\.?)\s+by\s+/i) && cleaned.match?(/[\(\[]/)
      cleaned, nested_vetoed = strip_nested_bracketed_illustrator_credits(cleaned)
      vetoed ||= nested_vetoed
    end
    [ cleaned, vetoed ]
  end

  def strip_inline_illustrator_credit_in_tag(tag, external_author_continuation_status: :none)
    vetoed = false
    tag_scanner = nil
    tag_limit = tag.bytesize - 1
    replaced = tag.gsub(BRACKETED_INLINE_ILLUSTRATOR_CREDIT) do
      m = Regexp.last_match
      candidate = m[:names]
      remainder = ""
      peeled_overcap_author = false
      while !candidate.empty? && !plausible_illustrator_credit_names?(candidate)
        break unless (comma_idx = candidate.rindex(/[,;]\s*/))

        peeled_piece = candidate[(comma_idx + 1)..].to_s.strip
        if overcap_author_continuation?(peeled_piece) ||
            (author_continuation?(peeled_piece) && !author_matches_segment?(candidate[0...comma_idx].to_s.strip))
          peeled_overcap_author = true
          break
        end
        remainder = "#{candidate[comma_idx..]}#{remainder}"
        candidate = candidate[0...comma_idx]
      end
      if !peeled_overcap_author && %w[, ; - – —].include?(m[:tail].strip)
        tag_scanner ||= StringScanner.new(tag)
        cont_status = author_continuation_status_at(tag, m.byteoffset(0).last, limit: tag_limit, scanner: tag_scanner)
        if cont_status == :overcap || (cont_status == :author && !author_matches_segment?(candidate.to_s.strip))
          peeled_overcap_author = true
        end
      end
      if !peeled_overcap_author && (
        external_author_continuation_status == :overcap ||
        (external_author_continuation_status == :author && !author_matches_segment?(candidate.to_s.strip))
      )
        peeled_overcap_author = true
      end
      if !peeled_overcap_author && plausible_illustrator_credit_names?(candidate)
        if remainder.empty?
          if m[:lead].start_with?("(", "[")
            m[:tail].end_with?(")", "]") ? "#{m[:lead]}#{m[:tail]}" : m[:lead]
          else
            m[:tail]
          end
        else
          stripped_rem = remainder.sub(/\A,\s*/, "")
          prefix = m[:lead].start_with?("(", "[") ? m[:lead] : ", "
          "#{prefix}#{stripped_rem}#{m[:tail]}"
        end
      else
        vetoed = true
        m[0]
      end
    end
    [ replaced, vetoed ]
  end

  def strip_nested_bracketed_illustrator_credits(source)
    sorted_spans = merge_spans(protected_title_spans(source))
    closers = compute_matching_closers(source)
    vetoed = false
    rebuilt = +""
    cursor = 0
    pos = 0
    span_index = 0
    len = source.bytesize
    while pos < len
      byte = source.getbyte(pos)
      if (byte == 40 || byte == 91) && (close_pos = closers[pos])
        span = pos...(close_pos + 1)
        span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
        if !(span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index]))
          outer = source.byteslice(span)
          if outer.match?(/(?:illustrated|illus\.?)\s+by\s+/i) && outer.byteslice(1...-1).match?(/[\(\[]/)
            inner_children = []
            stripped_outer = +outer.byteslice(0, 1)
            all_children_valid = true
            chunk_start = pos + 1
            i = pos + 1
            while i < close_pos
              cbyte = source.getbyte(i)
              if (cbyte == 40 || cbyte == 91) && (child_close = closers[i]) && child_close < close_pos
                child = source.byteslice(i..child_close)
                if nested_illustrator_metadata_tag?(child)
                  stripped_outer << source.byteslice(chunk_start...i) if i > chunk_start
                  inner_children << child
                  stripped_outer << " "
                  i = child_close + 1
                  chunk_start = i
                else
                  all_children_valid = false
                  break
                end
              elsif cbyte == 40 || cbyte == 91 || cbyte == 41 || cbyte == 93
                all_children_valid = false
                break
              else
                i += 1
              end
            end
            stripped_outer << source.byteslice(chunk_start...close_pos) if all_children_valid && close_pos > chunk_start
            stripped_outer << outer.byteslice(-1, 1)
            if all_children_valid && inner_children.any?
              normalized_outer = stripped_outer.gsub(/\s+([,;\)\]])/, '\1').gsub(/\s+/, " ")
              cont_status = author_continuation_status_at(source, close_pos + 1, allow_leading_separators: true)
              replaced_outer, tag_vetoed = strip_inline_illustrator_credit_in_tag(
                normalized_outer,
                external_author_continuation_status: cont_status
              )
              if tag_vetoed
                vetoed = true
              elsif replaced_outer != normalized_outer
                rebuilt << source.byteslice(cursor...pos) if pos > cursor
                remaining = replaced_outer.match?(/\A[\(\[]\s*[\)\]]\z/) ? "" : replaced_outer
                rebuilt << " #{[ remaining, *inner_children ].reject(&:empty?).join(' ')} "
                cursor = close_pos + 1
                pos = close_pos + 1
                next
              end
            end
          end
        end
        pos = close_pos + 1
      else
        pos += 1
      end
    end
    return [ source, vetoed ] if cursor.zero?

    rebuilt << source.byteslice(cursor..) if cursor < len
    [ rebuilt, vetoed ]
  end

  def nested_illustrator_metadata_tag?(tag)
    return false if tag.length < 3

    inner = tag[1...-1].strip
    return false if inner.empty? || author_matches_segment?(inner)
    return true if tag.match(BRACKETED_PUBLICATION_YEAR)&.[](0) == tag ||
      tag.match(BRACKETED_EDITION_NOTE)&.[](0) == tag ||
      ((ord = inner.match(ORDINAL_EDITION_NOTE)) && ord[0] == inner && ord[:number].to_i.positive? && ord[:suffix].downcase == ordinal_suffix(ord[:number].to_i)) ||
      ((h = tag.match(EXACT_BRACKETED_HEX_HASH)) && bracketed_hex_hash_token?(h[:hash]))

    words = inner.downcase.scan(/[[:alpha:]][[:alpha:]\p{M}]*/)
    return false if words.empty? || inner.match?(/\d/)

    words.all? do |word|
      word != "abridged" && word != "abr" && word != "chapters" && ignorable_release_tokens.include?(word)
    end
  end

  def author_continuation?(text)
    prefix = continuation_prefix(text)
    !prefix.empty? && (author_matches_segment?(prefix) || abbreviated_author_matches_segment?(prefix))
  end

  def overcap_author_continuation?(text)
    prefix = continuation_prefix(text)
    !prefix.empty? &&
      author_matches_segment?(prefix) &&
      !author_matches_segment_within_word_cap?(prefix.split, max_content_words: 2, count_hyphen_parts: true)
  end

  def continuation_prefix(text)
    trimmed = text.to_s.strip
    return "" if trimmed.empty?

    open_byte = trimmed.getbyte(0)
    if open_byte == 40 || open_byte == 91
      close_byte = open_byte == 40 ? 41 : 93
      scan = 1
      close_pos = nil
      while scan < trimmed.bytesize
        b = trimmed.getbyte(scan)
        if b == close_byte
          close_pos = scan
          break
        elsif b == 40 || b == 91 || b == 41 || b == 93
          break
        end
        scan += 1
      end
      return "" unless close_pos

      trimmed = trimmed.byteslice(1...close_pos).to_s.scrub.strip
      return "" if trimmed.empty?
    end

    prefix = if (boundary_match = trimmed.match(ILLUSTRATOR_BOUNDARY))
      trimmed.byteslice(0...boundary_match.byteoffset(0).first).to_s.strip
    else
      trimmed
    end
    clean_continuation_field(prefix)
  end

  def clean_continuation_field(text)
    prefix = text.to_s.strip.sub(/\A[._]+/, "").strip
    prefix = prefix.sub(/\s+-(?:xpost|postbot|obfuscated|scrambled|asrequested)\b.*\z/i, "").strip
    prefix = prefix.sub(AUTHOR_CONTINUATION_LEADING_MARKER, "").strip
    prefix = prefix.split(/\s*[|\/:•·]\s*/, 2).first.to_s.strip
    prefix = prefix.sub(/[\s|\/:•·\-–—._]+\z/, "").strip
    prefix = prefix.sub(/\A[._]+/, "").strip
    prefix.sub(AUTHOR_CONTINUATION_LEADING_MARKER, "").strip
  end

  def author_continuation_status_at(source, offset, limit: source.bytesize, scanner: nil, allow_leading_separators: false)
    scan_result = each_author_continuation_prefix_at(source, offset, limit: limit, scanner: scanner, allow_leading_separators: allow_leading_separators) do |prefix|
      if author_matches_segment?(prefix)
        return author_matches_segment_within_word_cap?(prefix.split, max_content_words: 2, count_hyphen_parts: true) ? :author : :overcap
      end
      return :author if !prefix.match?(/\A(?:illustrated|illus\.?)\s+by\b/i) && abbreviated_author_matches_segment?(prefix)
    end
    scan_result == :unresolved ? :author : :none
  end

  def each_author_continuation_prefix_at(source, offset, limit: source.bytesize, scanner: nil, allow_leading_separators: false, depth: 0)
    return :ok if offset >= limit
    return :unresolved if depth >= 8

    scanner ||= StringScanner.new(source)
    pos = offset
    step = 0
    while pos < limit
      prev_pos = pos
      scanner.pos = pos
      if step.positive? || allow_leading_separators
        scanner.skip(AUTHOR_CONTINUATION_SEPARATORS)
      else
        scanner.skip(/\s*/)
      end
      field_start = scanner.pos
      break if field_start >= limit
      break if scanner.check(ILLUSTRATOR_CREDIT_PREFIX_LOOKAHEAD)

      open_byte = source.getbyte(field_start)
      if open_byte == 40 || open_byte == 91
        close_byte = open_byte == 40 ? 41 : 93
        stack = [ close_byte ]
        scan = field_start + 1
        close_pos = nil
        over_depth = false
        while scan < limit
          b = source.getbyte(scan)
          if b == 40 || b == 91
            if stack.length >= 8
              over_depth = true
              break
            end

            stack << (b == 40 ? 41 : 93)
          elsif b == 41 || b == 93
            break unless stack.last == b

            stack.pop
            if stack.empty?
              close_pos = scan
              break
            end
          end
          scan += 1
        end
        return :unresolved if over_depth || close_pos.nil?

        tag = source.byteslice(field_start..close_pos).to_s.scrub
        inner = source.byteslice((field_start + 1)...close_pos).to_s.scrub.strip
        inner_status = each_author_continuation_prefix_at(
          source,
          field_start + 1,
          limit: close_pos,
          scanner: StringScanner.new(source),
          allow_leading_separators: true,
          depth: depth + 1
        ) { |sub_prefix| yield sub_prefix }
        return :unresolved if inner_status == :unresolved
        return :stopped unless nested_illustrator_metadata_tag?(tag) ||
          inner.match?(AUTHOR_CONTINUATION_BRIDGE_TOKEN) ||
          inner_status == :ok

        pos = close_pos + 1
      else
        scanner.pos = field_start
        matched_boundary = scanner.scan_until(ILLUSTRATOR_BOUNDARY)
        end_byte = matched_boundary ? [ scanner.pos - scanner.matched_size, limit ].min : limit
        if end_byte > field_start
          raw_field = source.byteslice(field_start...end_byte).to_s.scrub.strip
          all_metadata_or_bridge = true
          each_continuation_subpart(raw_field) do |subpart|
            stripped_sub = subpart.strip
            cleaned_sub = clean_continuation_field(stripped_sub)
            yield cleaned_sub unless cleaned_sub.empty?
            next if stripped_sub.empty? ||
              stripped_sub.match?(/\A[._]+\z/) ||
              stripped_sub.match?(AUTHOR_CONTINUATION_BRIDGE_TOKEN) ||
              unbracketed_illustrator_metadata_field?(cleaned_sub) ||
              unbracketed_illustrator_metadata_field?(stripped_sub)

            all_metadata_or_bridge = false
            break
          end
          return :stopped unless all_metadata_or_bridge
        end
        break unless matched_boundary && scanner.pos <= limit

        matched_text = scanner.matched.to_s.strip
        if matched_text.start_with?("(", "[")
          pos = scanner.pos - 1
        elsif matched_text.match?(/\A[,;\-–—._]\z/) ||
            unbracketed_illustrator_metadata_field?(matched_text) ||
            unbracketed_illustrator_metadata_field?(matched_text.sub(/\A[._]+/, ""))
          pos = scanner.pos
        else
          return :stopped
        end
      end
      break if pos <= prev_pos

      step += 1
    end
    :ok
  end

  def each_continuation_subpart(raw_field)
    raw_field.split(/\s*(?:[|\/:•·–—+]|&)\s*/).each do |chunk|
      each_hyphen_and_byline_subpart(chunk) { |piece| yield piece }
    end
  end

  def each_hyphen_and_byline_subpart(chunk)
    cursor = 0
    len = chunk.bytesize
    while cursor < len
      dash_idx = chunk.byteindex("-", cursor)
      if dash_idx
        left = chunk.byteslice(cursor...dash_idx).to_s.strip
        after_peek = chunk.byteslice(dash_idx + 1, 12).to_s.scrub
        if !left.empty? && dash_idx + 1 < len && (
          unbracketed_illustrator_metadata_field?(left) ||
          left.match?(AUTHOR_CONTINUATION_BRIDGE_TOKEN) ||
          after_peek.match?(/\A\s*by(?:[\s:._\-–—]+|\z)/i)
        )
          yield_byline_split_subparts(left) { |piece| yield piece }
          cursor = dash_idx + 1
          next
        end
      end
      rem = chunk.byteslice(cursor..).to_s
      yield_byline_split_subparts(rem) { |piece| yield piece }
      break
    end
  end

  def yield_byline_split_subparts(text)
    cursor = 0
    len = text.bytesize
    scanner = StringScanner.new(text)
    while cursor < len
      scanner.pos = cursor
      break unless scanner.scan_until(AUTHOR_CONTINUATION_BYLINE_SPLIT)

      m_end = scanner.pos
      m_start = m_end - scanner.matched_size
      left = text.byteslice(cursor...m_start).to_s.strip
      if !left.empty? && m_end < len && (
        unbracketed_illustrator_metadata_field?(left) ||
        unbracketed_illustrator_metadata_field?(left.tr("._", " ")) ||
        left.match?(AUTHOR_CONTINUATION_BRIDGE_TOKEN)
      )
        yield left
        cursor = m_end
      else
        break
      end
    end
    rem = text.byteslice(cursor..).to_s.strip
    if (trailing_by = rem.match(AUTHOR_CONTINUATION_TRAILING_BYLINE))
      before_by = rem.byteslice(0...trailing_by.byteoffset(0).first).to_s.strip
      if !before_by.empty? && (
        unbracketed_illustrator_metadata_field?(before_by) ||
        unbracketed_illustrator_metadata_field?(before_by.tr("._", " ")) ||
        before_by.match?(AUTHOR_CONTINUATION_BRIDGE_TOKEN)
      )
        yield before_by
        return
      end
    end
    yield rem unless rem.empty?
  end

  def unbracketed_illustrator_metadata_field?(text)
    cleaned = text.to_s.strip
    return false if cleaned.empty?
    return true if cleaned.match?(PUBLICATION_YEAR_TOKEN) || cleaned.match?(/\A\d{1,3}(?:st|nd|rd|th)\z/i)
    return true if (ord = cleaned.match(ORDINAL_EDITION_NOTE)) &&
      ord[0] == cleaned &&
      ord[:number].to_i.positive? &&
      ord[:suffix].downcase == ordinal_suffix(ord[:number].to_i)
    return true if "(#{cleaned})".match(BRACKETED_EDITION_NOTE)&.[](0) == "(#{cleaned})"

    words = cleaned.downcase.scan(/[[:alpha:]][[:alpha:]\p{M}]*/)
    words.any? && !cleaned.match?(/\d/) && words.all? do |word|
      word != "abridged" && word != "abr" && word != "chapters" && ignorable_release_tokens.include?(word)
    end
  end

  def plausible_illustrator_credit_names?(names)
    segments = names.to_s.split(ILLUSTRATOR_CONJUNCTION)
    return false unless segments.length.between?(1, 2)

    all_corroborated = true
    valid = segments.all? do |segment|
      raw_tokens = segment.split
      if author_matches_segment_within_word_cap?(raw_tokens, max_content_words: 2, count_hyphen_parts: true)
        true
      else
        all_corroborated = false
        plausible_person_name_tokens?(
          raw_tokens,
          require_title_case: false,
          max_content_words: 2,
          disallowed_words: active_non_bare_narrator_words,
          count_hyphen_parts: true,
          reject_languages: false
        )
      end
    end
    valid && (segments.length == 1 || all_corroborated)
  end

  def strip_ordinal_edition_notes(source)
    gsub_outside_spans(source, ORDINAL_EDITION_NOTE) do |match|
      number = match[:number].to_i
      number.positive? && match[:suffix].downcase == ordinal_suffix(number) ? stripped_bracket_replacement(source, *match.byteoffset(0)) : match[0]
    end
  end

  def ordinal_suffix(number)
    return "th" if (number % 100).between?(11, 13)

    { 1 => "st", 2 => "nd", 3 => "rd" }.fetch(number % 10, "th")
  end

  def strip_unbracketed_illustrator_credits(source)
    vetoed = false
    bracket_depth = 0
    scan_pos = 0
    cleaned = gsub_outside_spans(source, UNBRACKETED_ILLUSTRATOR_CREDIT, span_capture: :credit) do |match|
      credit_start = match.byteoffset(:credit).first
      while scan_pos < credit_start
        byte = source.getbyte(scan_pos)
        if byte == 40 || byte == 91
          bracket_depth += 1
        elsif (byte == 41 || byte == 93) && bracket_depth.positive?
          bracket_depth -= 1
        end
        scan_pos += 1
      end

      if bracket_depth.positive?
        vetoed = true
        next match[0]
      end

      boundary_str = match[:boundary].strip
      is_metadata_boundary = unbracketed_illustrator_metadata_field?(boundary_str)
      if [ ",", ";", "-", "–", "—", "(", "[" ].include?(boundary_str) || is_metadata_boundary
        cont_offset = (boundary_str == "(" || boundary_str == "[") ? match.byteoffset(:boundary).last - 1 : match.byteoffset(0).last
        cont_status = author_continuation_status_at(source, cont_offset, allow_leading_separators: is_metadata_boundary)
        if cont_status == :overcap || (cont_status == :author && !author_matches_segment?(match[:names].to_s.strip))
          vetoed = true
          next match[0]
        end
      end

      names = match[:names]
      boundary = match[:boundary]
      if (usenet_tail = names.slice(SINGLE_TRAILING_USENET_SUFFIX))
        names = names.byteslice(0...(names.bytesize - usenet_tail.bytesize))
        boundary = "#{usenet_tail}#{boundary}"
      end

      if plausible_unbracketed_person_name?(names)
        " #{boundary}"
      else
        vetoed = true
        match[0]
      end
    end
    [ cleaned, vetoed ]
  end

  def plausible_unbracketed_person_name?(names)
    segments = names.to_s.split(/(?:[\s._]+and[\s._]+|\s*&\s*)/i)
    return false unless segments.length.between?(1, 2)

    all_corroborated = true
    valid = segments.all? do |segment|
      raw_tokens = segment.split(/[\s._]+/).reject(&:empty?)
      if author_matches_segment_within_word_cap?(raw_tokens, max_content_words: 2, count_hyphen_parts: true)
        true
      else
        all_corroborated = false
        plausible_person_name_tokens?(
          raw_tokens,
          require_title_case: false,
          max_content_words: 2,
          disallowed_words: active_non_bare_narrator_words,
          count_hyphen_parts: true
        )
      end
    end
    valid && (segments.length == 1 || all_corroborated)
  end

  def author_matches_segment_within_word_cap?(raw_tokens, max_content_words:, count_hyphen_parts: true)
    expanded_tokens = raw_tokens.flat_map { |token| token.split(/[._]+/) }.reject(&:empty?)
    return false unless expanded_tokens.length.between?(1, 5)

    content_words = 0
    expanded_tokens.each_with_index do |token, index|
      downcased = token.downcase
      next if index.positive? && index < expanded_tokens.length - 1 && NAME_PARTICLES.include?(downcased)
      next if initial_name_token?(token, require_title_case: false)

      content_words += count_hyphen_parts ? token.split("-").reject(&:empty?).length : 1
    end

    content_words.between?(1, max_content_words) && author_matches_segment?(raw_tokens.join(" "))
  end

  def author_matches_segment?(segment)
    return false if @book.author.blank?

    tokens = TitleKey.new(segment).canonical.split
    tokens.any? && coauthor_phrase_set.include?(tokens)
  end

  def coauthor_abbreviation_index
    @coauthor_abbreviation_index ||= begin
      compact_exact_keys = Set.new
      exact_keys = Set.new
      first_initial_keys = Set.new
      multi_first_initial_keys = Set.new
      coauthor_raw_names.each do |author_name|
        parts = author_name.scan(/[[:alpha:]]+/)
        next if parts.size < 2

        surname = parts.last.downcase
        initials = parts[0...-1].map { |part| part[0].downcase }
        joined = initials.join
        compact_exact_keys.add("#{joined}#{surname}")
        exact_keys.add([ joined, surname ])
        first_initial_keys.add([ initials.first, surname ])
        multi_first_initial_keys.add([ initials.first, surname ]) if initials.size > 1
      end
      [ compact_exact_keys, exact_keys, first_initial_keys, multi_first_initial_keys ]
    end
  end

  def abbreviated_author_matches_segment?(segment)
    return false if @book.author.blank?

    trimmed = segment.to_s.strip.gsub(ABBREVIATED_AUTHOR_EDGE_PUNCT, "").strip
    return false if trimmed.empty?

    compact_exact_keys, exact_keys, first_initial_keys, multi_first_initial_keys = coauthor_abbreviation_index
    return false if exact_keys.empty?

    if trimmed.match?(/\A[[:alpha:]\s._]+\z/)
      compact = trimmed.gsub(/[\s._]+/, "").downcase
      return true if compact_exact_keys.include?(compact)
    end

    tokens = trimmed.scan(/[[:alpha:]]+/).map(&:downcase)
    return false if tokens.size < 2

    surname = tokens.last
    given = tokens[0...-1]
    if given.all? { |tok| tok.length == 1 }
      joined = given.join
      return true if exact_keys.include?([ joined, surname ])
      return true if given.length >= 2 && first_initial_keys.include?([ given.first, surname ])
      return true if given.length == 1 && multi_first_initial_keys.include?([ given.first, surname ])
    end
    false
  end

  def coauthor_raw_names
    @coauthor_raw_names ||= begin
      raw = @book.author.to_s
      parts = raw.split(/\s*(?:,\s*&\s*|,\s+and\s+|\s+and\s+|\s*&\s*|;\s*)/i).map(&:strip).reject(&:empty?)
      parts.length <= 1 ? [ raw ] : ([ raw ] + parts).uniq
    end
  end

  def coauthor_phrase_set
    @coauthor_phrase_set ||= begin
      set = author_phrase_lists.to_set
      parts = coauthor_raw_names
      if parts.length > 1
        parts.drop(1).each do |part|
          TitleKey.new(SequenceMarker.neutralize(part)).forms.each { |form| set.add(form.split) }
        end
      end
      set
    end
  end

  def mask_series_gap_slice(slice, sorted_spans, boundary_span:, offset:)
    return mask_spans_in_slice(slice, sorted_spans, offset: offset) unless boundary_span

    slice_end = offset + slice.bytesize
    return mask_spans_in_slice(slice, sorted_spans, offset: offset) unless spans_overlap?(offset...slice_end, boundary_span)

    spans = (sorted_spans + [ boundary_span ]).sort_by(&:begin)
    masked = +""
    cursor = offset
    spans.each do |span|
      next if span.end <= cursor
      break if span.begin >= slice_end

      clamped_start = [ span.begin, cursor ].max
      clamped_end = [ span.end, slice_end ].min
      masked << slice.byteslice((cursor - offset)...(clamped_start - offset)) if clamped_start > cursor
      masked << (span == boundary_span ? " titleboundary " : (" " * (clamped_end - clamped_start)))
      cursor = clamped_end
    end
    masked << slice.byteslice((cursor - offset)..) if cursor < slice_end
    masked
  end

  def mask_non_content_spans_for_series_scan(source, keep_first_title: true)
    return source if source.empty?

    title_spans = merge_spans(protected_title_spans(source))
    first_title = keep_first_title ? title_spans.first : nil
    spans_to_mask = keep_first_title ? title_spans.drop(1) : title_spans.dup
    if @book.narrator.present?
      narrator_spans = merge_spans(phrase_spans_for_phrases(source, recorded_narrator_span_phrases))
      narrator_spans.each do |span|
        next if first_title && spans_overlap?(span, first_title)

        spans_to_mask << span
      end
    end
    return source if spans_to_mask.empty? && first_title.nil?

    mask_series_gap_slice(source, merge_spans(spans_to_mask), boundary_span: first_title, offset: 0)
  end

  def scan_last_series_token(slice, current_last_token = nil)
    last_token = current_last_token
    SequenceMarker.neutralize(slice).scan(SERIES_GAP_TOKEN_PATTERN) do |token|
      downcased = token.downcase
      next if %w[a an the].include?(downcased) ||
        downcased.match?(/\A\d+(?:kbps)?\z/) ||
        ignorable_release_tokens.include?(downcased) ||
        (token.match?(/\A[ivxlcdm]+\z/i) && TitleKey.new(token).canonical.match?(/\A\d+\z/))

      last_token = token
    end
    last_token
  end

  def normalized_series_forms(series_text)
    stripped_article = series_text.to_s.strip.sub(LEADING_SERIES_ARTICLE, "")
    raw_forms = TitleKey.new(series_text).forms + TitleKey.new(stripped_article).forms
    raw_forms.flat_map { |form|
      without_article = form.sub(LEADING_SERIES_ARTICLE, "")
      [ form, form.delete(" "), without_article, without_article.delete(" ") ]
    }.compact_blank.uniq
  end

  def bracketed_series_positions_by_form(source, initial_last_token: nil)
    return {} unless BRACKETED_SERIES_TAG.match?(source)

    scan_bracketed_series_tags(source, initial_last_token: initial_last_token).last
  end

  def scan_bracketed_series_tags(source, initial_last_token: nil, prior_positions: nil)
    title_spans = merge_spans(protected_title_spans(source))
    repeated_title_spans = initial_last_token ? title_spans : title_spans.drop(1)
    narrator_spans = @book.narrator.present? ? merge_spans(phrase_spans_for_phrases(source, recorded_narrator_span_phrases)) : []
    first_title = initial_last_token ? nil : title_spans.first
    masked_spans = merge_spans(
      repeated_title_spans + narrator_spans.reject { |span| first_title && spans_overlap?(span, first_title) }
    )
    scan_pos = 0
    last_token = initial_last_token
    disallowed = active_series_disqualifying_words
    span_index = 0
    candidates = []
    expected_position = recorded_series_position_tuple
    positions_by_series = Hash.new { |h, k| h[k] = Set.new }
    prior_positions&.each { |form, tuples| positions_by_series[form].merge(tuples) }
    source.scan(BRACKETED_SERIES_TAG) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < title_spans.length && title_spans[span_index].end <= span.begin
      next if span_index < title_spans.length && spans_overlap?(span, title_spans[span_index])
      next unless first_title && span_end <= first_title.begin

      if span_start > scan_pos
        gap = mask_series_gap_slice(source.byteslice(scan_pos...span_start), masked_spans, boundary_span: first_title, offset: scan_pos)
        last_token = scan_last_series_token(gap, last_token)
      end
      scan_pos = span_end
      preceded_by_continuation = last_token && (
        SERIES_LEADING_CONTINUATION_WORDS.include?(last_token.downcase) ||
        CONTINUATION_SYMBOL_TOKENS.include?(last_token)
      )
      series_text = match[:series].to_s
      raw_tokens = series_text.split
      words = series_text.downcase.gsub(APOSTROPHE_CHAR_PATTERN, " ").scan(/[[:alpha:]][[:alpha:]\p{M}]*/)
      joined_tokens = raw_tokens.map { |token| token.downcase.delete("-") }
      has_content_word = words.any? do |word|
        !RELEASE_STOPWORDS.include?(word) &&
          !ignorable_release_tokens.include?(word) &&
          !SEQUENCE_MARKER_WORDS_SET.include?(word) &&
          !compact_sequence_number_suffix?(word) &&
          !compact_sequence_marker_token?(word)
      end
      trailing_sequence_marker = words.last && SEQUENCE_MARKER_WORDS_SET.include?(words.last)
      valid = words.any? &&
        corroborated_series_match?(series_text) &&
        !preceded_by_continuation &&
        !SERIES_LEADING_CONTINUATION_WORDS.include?(words.first) &&
        !RELEASE_STOPWORDS.include?(words.last) &&
        !trailing_sequence_marker &&
        words.last != "game" &&
        !(words.last == "games" && words.first != "the") &&
        !(raw_tokens.length == 1 && raw_tokens.first.match?(/\A[[:upper:]]{1,3}\z/)) &&
        !series_tag_has_sequence_marker?(series_text, raw_tokens, words) &&
        !contains_disqualifying_phrase?(words, disallowed) &&
        joined_tokens.none? { |token| disqualifying_word?(token, disallowed) } &&
        raw_tokens.none? { |token| disqualifying_raw_token?(token, disallowed) } &&
        words.none? { |word| disqualifying_word?(word, disallowed) } &&
        has_content_word
      if valid
        series_forms = normalized_series_forms(series_text)
        whole_str, frac_str = TitleKey.normalize_decimal_digits(match[:index]).split(".", 2)
        frac = frac_str&.sub(/0+\z/, "")
        position_tuple = frac.present? ? [ whole_str.to_i, frac ] : [ whole_str.to_i ]
        position_allowed = if expected_position.present?
          position_tuple == expected_position
        else
          position_tuple == [ 0 ] || position_tuple == [ 1 ]
        end
        if position_allowed
          series_forms.each do |form|
            positions_by_series[form] << position_tuple
            @observed_series_positions_by_form[form] << position_tuple if @observed_series_positions_by_form
          end
          candidates << [ span_start, span_end, series_forms ]
        else
          last_token = "]"
        end
      elsif has_content_word
        last_token = "]"
      end
    end

    [ candidates, positions_by_series ]
  end

  def strip_bracketed_series_tags(source, initial_last_token: nil, prior_positions: nil)
    return source unless BRACKETED_SERIES_TAG.match?(source)

    candidates, positions_by_series = scan_bracketed_series_tags(
      source,
      initial_last_token: initial_last_token,
      prior_positions: prior_positions
    )
    return source if candidates.empty?

    rebuilt = +""
    cursor = 0
    candidates.each do |span_start, span_end, series_forms|
      next if series_forms.any? { |form| positions_by_series[form].size > 1 }

      rebuilt << source.byteslice(cursor...span_start) if span_start > cursor
      rebuilt << stripped_bracket_replacement(source, span_start, span_end)
      cursor = span_end
    end
    rebuilt << source.byteslice(cursor..) if cursor < source.bytesize
    rebuilt
  end

  def series_tag_has_sequence_marker?(series_text, raw_tokens, words)
    contains_sequence_marker?(series_text, raw_tokens, words)
  end

  def contains_sequence_marker?(text, raw_tokens, words)
    return true if SequenceMarker.numbers(text).any?
    return true if raw_tokens.any? do |token|
      compact_sequence_marker_token?(token) ||
        compact_sequence_marker_token?(token.gsub(SEQUENCE_TOKEN_PUNCTUATION, ""))
    end

    words.each_cons(2).any? do |marker, value|
      SEQUENCE_MARKER_WORDS_SET.include?(marker) &&
        (ENGLISH_CARDINAL_WORDS.include?(value) ||
          (marker != "t" && compact_single_alpha_sequence_number?(value)))
    end
  end

  def active_series_disqualifying_words
    return SERIES_DISQUALIFYING_WORDS if @book.comicbook?

    @active_series_disqualifying_words ||= SERIES_DISQUALIFYING_WORDS | NON_COMIC_DISQUALIFYING_WORDS
  end

  def disqualifying_scene_group?(group_name, allow_audio_chaptered: false)
    return false if allow_audio_chaptered && group_name.to_s.downcase == "chaptered"
    return true if !@book.audiobook? && compact_audio_label_token?(group_name)
    return true if !@book.ebook? && compact_ebook_label_token?(group_name)
    return true if !@book.comicbook? && compact_comic_label_token?(group_name)
    return true if compact_collection_label_token?(group_name)

    series_group_status = classify_compact_series_group(group_name)
    return true if series_group_status == :conflict
    return false if series_group_status == :match

    compact_sequence_marker_token?(group_name) ||
      compact_embedded_partial_or_range_token?(group_name) ||
      (series_group_status != :matched_non_benign && uncorroborated_compact_series_group?(group_name)) ||
      disqualifying_raw_token?(group_name, active_scene_group_disqualifying_words)
  end

  def uncorroborated_compact_series_group?(group_name)
    raw = group_name.to_s
    if (m = raw.match(UNCORROBORATED_COMPACT_SERIES_GROUP_PATTERN))
      prefix_down = m[:prefix].downcase
      num = m[:num]
      tail = m[:tail]
      tail_down = tail.downcase
      unless (prefix_down == "azw" && num == "3") ||
          (num.length == 4 && num.match?(PUBLICATION_YEAR_TOKEN)) ||
          compact_benign_tail?(prefix_down, raw_tail: m[:prefix], suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
          compact_all_metadata_tail?(prefix_down, m[:prefix]) ||
          compact_uncorroborated_numeric_tail_allowed?(num, tail_down, tail)
        return true
      end
    end

    if (rm = raw.match(UNCORROBORATED_COMPACT_ROMAN_SERIES_GROUP_PATTERN))
      prefix = rm[:prefix]
      roman = rm[:roman]
      tail = rm[:tail]
      if prefix.bytesize >= 3 && tail.bytesize >= 3
        prefix_down = prefix.downcase
        tail_down = tail.downcase
        unless compact_benign_tail?(prefix_down, raw_tail: prefix, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
            compact_all_metadata_tail?(prefix_down, prefix) ||
            compact_upper_roman_word_excluded?(roman.downcase + tail_down, roman + tail) ||
            (roman == "I" && compact_single_i_ordinary_word?(roman.downcase + tail_down, roman + tail)) ||
            compact_allowed_series_tail?(tail_down, tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
          return true
        end
      end
    end

    if (am = raw.match(UNCORROBORATED_COMPACT_ACRONYM_ROMAN_GROUP_PATTERN))
      prefix = am[:prefix]
      if prefix.bytesize >= 3
        prefix_down = prefix.downcase
        unless compact_benign_tail?(prefix_down, raw_tail: prefix, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
            compact_all_metadata_tail?(prefix_down, prefix)
          upper = am[:upper]
          tail = am[:tail]
          max_acronym = [ 6, upper.bytesize - 2 ].min
          (2..max_acronym).each do |acronym_len|
            after_acronym = "#{upper.byteslice(acronym_len..)}#{tail}"
            if (mm = after_acronym.match(COMPACT_ACRONYM_ROMAN_META_TAIL)) &&
                compact_allowed_series_tail?(mm[:meta].downcase, mm[:meta], suffixes: COMPACT_BROAD_SERIES_AFFIXES)
              next
            end
            next unless (tm = after_acronym.match(COMPACT_UNCORROBORATED_ACRONYM_ROMAN_TAIL))

            roman = tm[:roman]
            title = tm[:title]
            next unless title.bytesize >= 3

            title_down = title.downcase
            combined_raw = "#{roman}#{title}"
            combined_down = "#{roman.downcase}#{title_down}"
            unless compact_upper_roman_word_excluded?(combined_down, combined_raw) ||
                (roman == "I" && compact_single_i_ordinary_word?(combined_down, combined_raw)) ||
                compact_allowed_series_tail?(title_down, title, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
              return true
            end
          end
        end
      end
    end

    if (um = raw.match(UNCORROBORATED_COMPACT_UPPER_ROMAN_GROUP_PATTERN))
      prefix = um[:prefix]
      if prefix.bytesize >= 3
        prefix_down = prefix.downcase
        unless compact_benign_tail?(prefix_down, raw_tail: prefix, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
            compact_all_metadata_tail?(prefix_down, prefix)
          upper = um[:upper]
          upper_down = upper.downcase
          upper_base = upper_down.sub(/\d+\z/, "")
          unless COMPACT_UPPER_ROMAN_MEDIAL_WORD_EXCLUSIONS.include?(upper_base) ||
              compact_upper_roman_word_excluded?(upper_down, upper) ||
              compact_allowed_series_tail?(upper_down, upper, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
              compact_all_metadata_tail?(upper_down, upper)
            max_acronym = [ 6, upper.bytesize - 5 ].min
            acronym_lens = [ 0 ]
            acronym_lens.concat((2..max_acronym).to_a) if max_acronym >= 2
            acronym_lens.each do |acronym_len|
              next if acronym_len.positive? && !upper.byteslice(0...acronym_len).match?(/\A[A-Z]{2,6}\z/)

              after_acronym = upper.byteslice(acronym_len..)
              next unless (tm = after_acronym.match(COMPACT_ACRONYM_ROMAN_UPPER_TITLE_TAIL))

              roman = tm[:rom]
              title = tm[:title]
              title_down = title.downcase
              after_down = after_acronym.downcase
              if roman.bytesize == 1
                next unless compact_single_upper_roman_title_valid?(roman, title, after_down, after_acronym, upper_down, acronym_len)
              end
              next if roman.end_with?("I") && compact_allowed_series_tail?(
                after_down.byteslice((roman.bytesize - 1)..),
                after_acronym.byteslice((roman.bytesize - 1)..),
                suffixes: COMPACT_BROAD_SERIES_AFFIXES
              )
              unless compact_upper_roman_word_excluded?(after_down, after_acronym) ||
                  compact_allowed_series_tail?(title_down, title, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
                  compact_all_metadata_tail?(title_down, title)
                return true
              end
            end
          end
        end
      end
    end

    false
  end

  def compact_uncorroborated_numeric_tail_allowed?(num, tail_down, raw_tail)
    if (ord = tail_down.match(/\A(?:st|nd|rd|th)(.*)\z/))
      rem = ord[1]
      return true if rem.empty? ||
        compact_allowed_series_tail?(rem, raw_tail.byteslice(2..), suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    end
    return true if !num.start_with?("0") && compact_direct_tech_tail?(tail_down, raw_tail, digits: num)

    compact_allowed_series_tail?(tail_down, raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
  end

  def compact_embedded_partial_or_range_token?(group_name)
    raw = group_name.to_s
    return false unless raw.bytesize.between?(5, 31) && raw.match?(/\A[A-Za-z0-9]+\z/)

    down = raw.downcase
    len = raw.bytesize
    scan_pos = 0
    while scan_pos < len
      byte = raw.getbyte(scan_pos)
      if byte >= 48 && byte <= 57
        start_pos = scan_pos
        scan_pos += 1 while scan_pos < len && (b = raw.getbyte(scan_pos)) >= 48 && b <= 57
        end_pos = scan_pos
        if start_pos >= 2 && end_pos < len
          digits = down.byteslice(start_pos...end_pos)
          raw_tail = raw.byteslice(end_pos..)
          tail = down.byteslice(end_pos..)
          prefix2_start = start_pos - 2
          prefix3_start = start_pos - 3
          is_prefix2_codec = start_pos >= 2 &&
            down.byteslice(prefix2_start, 2 + digits.bytesize).match?(/\A(?:mp3|fb2|cb7)\z/) &&
            (prefix2_start.zero? ||
              (raw.getbyte(prefix2_start) >= 65 && raw.getbyte(prefix2_start) <= 90) ||
              (raw.getbyte(prefix2_start - 1) >= 48 && raw.getbyte(prefix2_start - 1) <= 57))
          is_prefix3_codec = start_pos >= 3 &&
            down.byteslice(prefix3_start, 3 + digits.bytesize) == "azw3" &&
            (prefix3_start.zero? ||
              (raw.getbyte(prefix3_start) >= 65 && raw.getbyte(prefix3_start) <= 90) ||
              (raw.getbyte(prefix3_start - 1) >= 48 && raw.getbyte(prefix3_start - 1) <= 57))
          is_codec_digit = is_prefix2_codec || is_prefix3_codec
          is_ordinal = tail.match?(/\A(?:st|nd|rd|th)(?![a-z])/)
          return true if !is_ordinal && compact_leading_range_continuation?(tail, raw_tail, allow_alpha: false, allow_lowercase_lang_year: is_codec_digit)

          unless is_codec_digit || is_ordinal
            if (br_offset = compact_split_trailing_rate_offset(digits, tail, raw_tail)) && br_offset.positive?
              raw_tail = raw.byteslice((start_pos + br_offset)..)
              tail = down.byteslice((start_pos + br_offset)..)
              digits = digits.byteslice(0...br_offset)
            end
            if !digits.start_with?("0") && compact_direct_tech_tail?(tail, raw_tail, digits: digits)
              return true if compact_tail_has_continuation_conflict?("#{digits}#{tail}", "#{digits}#{raw_tail}", allow_lowercase_lang_year: true)
            elsif compact_tail_has_continuation_conflict?(tail, raw_tail)
              return true
            end
          end
        end
      else
        scan_pos += 1
      end
    end

    if (rm = down.match(COMPACT_EMBEDDED_EXPLICIT_RATIO_OR_RANGE)) && rm.byteoffset(0).first >= 2
      return true
    end

    if (pm = down.match(COMPACT_EMBEDDED_PARTIAL_UNIT_DIGITS)) && pm.byteoffset(0).first >= 2
      after_unit = down.byteslice(pm.byteoffset(1).first..)
      raw_after_unit = raw.byteslice(pm.byteoffset(1).first..)
      return true if compact_leading_sequence_digits?(after_unit, raw_after_unit)
    end

    pos = 2
    while pos < len
      byte = raw.getbyte(pos)
      prev_byte = raw.getbyte(pos - 1)
      down_byte = down.getbyte(pos)
      if down_byte == 98 || down_byte == 108 || down_byte == 116 || down_byte == 118
        return true if compact_embedded_strong_unit_at?(down, raw, pos)
      end
      if byte >= 65 && byte <= 90 && !(prev_byte >= 65 && prev_byte <= 90)
        sub_raw = raw.byteslice(pos..)
        sub_down = down.byteslice(pos..)
        return true if compact_leading_subdivision?(sub_down, sub_raw)
        return true if compact_collection_label_token?(sub_raw || sub_down)

        alpha_parsed = extract_leading_alpha_position(sub_raw, allow_large_roman: false)
        if alpha_parsed && alpha_parsed[1].present? &&
          compact_tail_has_continuation_conflict?(alpha_parsed[1], alpha_parsed[2])
          return true
        end
      end
      pos += 1
    end
    compact_embedded_alpha_range_or_list?(down, raw)
  end

  def compact_embedded_alpha_range_or_list?(down, raw)
    return false unless down.match?(COMPACT_EMBEDDED_ALPHA_CONNECTOR_HINT)

    len = down.bytesize
    pos = 3
    while pos < len - 1
      b = down.getbyte(pos)
      if b == 97 || b == 112 || b == 116 || b == 119
        sub_down = down.byteslice(pos..)
        conn = COMPACT_EMBEDDED_ALPHA_CONNECTORS.find do |c|
          sub_down.start_with?(c) && sub_down.bytesize > c.bytesize
        end
        if conn
          before_down = down.byteslice(0...pos)
          matched_roman = COMPACT_EMBEDDED_ROMAN_PREFIX_ENDS.find do |r|
            before_down.end_with?(r) && before_down.bytesize >= r.bytesize + 2 &&
              !(r == "i" && before_down.end_with?("cori")) &&
              !(r == "v" && down.match?(/vandal(?:s|ism)?\z/))
          end
          matched_cardinal = matched_roman.nil? && COMPACT_CARDINAL_WORDS_DESC.find do |w|
            before_down.end_with?(w) && before_down.bytesize >= w.bytesize + 2 &&
              !(w == "one" && COMPACT_CARDINAL_ONE_WHOLE_WORDS.include?(before_down))
          end
          if matched_roman || matched_cardinal
            sub_raw = raw.byteslice(pos..)
            is_named_conn = conn == "and" || conn == "plus" || conn == "with"
            allow_named = is_named_conn && (matched_roman.present? || matched_cardinal.present?)
            return true if compact_leading_range_continuation?(
              sub_down, sub_raw,
              allow_single_range_roman: true,
              allow_named_list: allow_named
            )
          end
        end
      end
      pos += 1
    end
    false
  end

  def compact_embedded_strong_unit_at?(down, raw, pos)
    len = down.bytesize
    units = COMPACT_STRONG_UPPER_ROMAN_UNITS_BY_BYTE[down.getbyte(pos)]
    return false unless units

    next_byte = down.getbyte(pos + 1)
    units.any? do |unit|
      after_pos = pos + unit.bytesize
      next false unless after_pos < len && next_byte == unit.getbyte(1)
      next false unless down.byteslice(pos, unit.bytesize) == unit
      next false if (unit == "book" || unit == "books") && pos >= 5 && down.byteslice(pos - 5, 5) == "audio"
      next false if unit.end_with?("s") && compact_plural_unit_steals_s_word?(down.byteslice((after_pos - 1)..), raw.byteslice((after_pos - 1)..))

      after_down = down.byteslice(after_pos..)
      after_raw = raw.byteslice(after_pos..)
      next false if compact_strong_unit_ordinary_word_excluded?(unit, after_down, after_raw, full_down: down, pos: pos)

      digit_byte = after_down.getbyte(0)
      if digit_byte >= 48 && digit_byte <= 57
        compact_leading_sequence_digits?(after_down, after_raw)
      else
        extract_leading_alpha_position(
          after_raw,
          allow_large_roman: false,
          allow_upper_roman_tail: true,
          allow_single_upper_roman_tail: true,
          allow_lower_roman: true,
          allow_single_lower_roman_tail: true,
          allow_lower_cardinal_tail: true
        ).present?
      end
    end
  end

  def compact_plural_unit_steals_s_word?(down_from_s, raw_from_s)
    return false unless down_from_s.match?(/\A(?:six|seven|second|special|signed|spanish|swedish)/)
    return true unless raw_from_s && raw_from_s.bytesize == down_from_s.bytesize

    s_byte = raw_from_s.getbyte(0)
    next_byte = raw_from_s.getbyte(1)
    !(s_byte.between?(97, 122) && next_byte.between?(65, 90))
  end

  def compact_strong_unit_ordinary_word_excluded?(unit, after_down, after_raw, full_down: nil, pos: 0)
    if unit == "book"
      return true if !after_raw.match?(/\A[IVX][A-Z]/) && after_down.match?(/\A(?:ings?|ish)/)
      return compact_ordinary_word_tail_excluded?(after_down, after_raw, /\A(?:ings?|ish|ies?)/)
    end

    if unit == "vol"
      return true if compact_ordinary_word_tail_excluded?(after_down, after_raw, /\A(?:v(?:e(?:ments?|rs|[drs])?|ing|ulus)|ition(?:al|s)?)/)
      return true if full_down && pos >= 3 && full_down.byteslice(pos - 3, 3) == "pro" &&
        compact_ordinary_word_tail_excluded?(after_down, after_raw, /\Aone/)
    end
    false
  end

  def compact_ordinary_word_tail_excluded?(after_down, after_raw, pattern)
    m = after_down.match(pattern)
    return false unless m

    rem_down = after_down.byteslice(m[0].bytesize..)
    return true if rem_down.empty?

    rem_raw = after_raw.byteslice(m[0].bytesize..)
    compact_benign_tail?(rem_down, raw_tail: rem_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
      compact_all_metadata_tail?(rem_down, rem_raw)
  end

  def compact_collection_label_token?(token)
    down = token.to_s.downcase
    len = down.bytesize
    return false unless len.between?(4, 31) && down.match?(/\A[a-z0-9]+\z/)
    return true if COMPACT_COLLECTION_AFFIXES.any? { |affix| down.start_with?(affix) || down.end_with?(affix) }
    return true if compact_collection_addition_match?(token.to_s, down)

    dp = Array.new(len + 1, 0)
    dp[0] = 1
    pos = 0
    while pos < len
      states = dp[pos]
      if states.positive?
        rest = down.byteslice(pos..)
        COLLECTION_UNIT_COMPONENTS.each do |comp|
          next unless rest.start_with?(comp)

          target = pos + comp.bytesize
          dp[target] |= ((states & 0b0101_0101) << 1) | (states & 0b1010_1010)
        end
        COLLECTION_QUANTIFIER_COMPONENTS.each do |comp|
          next unless rest.start_with?(comp)

          target = pos + comp.bytesize
          dp[target] |= ((states & 0b0011_0011) << 2) | (states & 0b1100_1100)
        end
        COLLECTION_CONTAINER_COMPONENTS.each do |comp|
          next unless rest.start_with?(comp)

          target = pos + comp.bytesize
          dp[target] |= ((states & 0b0000_1111) << 4) | (states & 0b1111_0000)
        end
        COLLECTION_NEUTRAL_MODIFIERS.each do |comp|
          next unless rest.start_with?(comp)

          dp[pos + comp.bytesize] |= states
        end
        if (range_len = collection_range_match_length(rest, exact: false))
          target = pos + range_len
          dp[target] |= ((states & 0b0011_0011) << 2) | (states & 0b1100_1100)
        end
        if (count_match = rest.match(COLLECTION_COUNT_PLURAL_UNIT))
          target = pos + count_match[0].bytesize
          set_unit = ((states & 0b0101_0101) << 1) | (states & 0b1010_1010)
          dp[target] |= ((set_unit & 0b0011_0011) << 2) | (set_unit & 0b1100_1100)
        end
        if (phrase_match = rest.match(COLLECTION_PHRASE_TOKEN))
          target = pos + phrase_match[0].bytesize
          set_quant = ((states & 0b0011_0011) << 2) | (states & 0b1100_1100)
          dp[target] |= ((set_quant & 0b0000_1111) << 4) | (set_quant & 0b1111_0000)
        end
        if (digit_match = rest.match(COLLECTION_DIGIT_TOKEN))
          dp[pos + digit_match[0].bytesize] |= states
        end
      end
      pos += 1
    end
    (dp[len] & 0b1110_1000).positive?
  end

  def compact_collection_addition_match?(raw, down)
    pos = 0
    len = down.bytesize
    while pos < len && (m = down.match(COMPACT_COLLECTION_ADDITION_PATTERN, pos))
      start_pos = m.begin(0)
      end_pos = m.end(0)
      pos = start_pos + 1
      after_down = down.byteslice(end_pos..)
      trail_word = COMPACT_COLLECTION_TRAILING_WORDS.find { |w| after_down.start_with?(w) }
      next if start_pos.zero? && !trail_word && m[0].match?(COMPACT_COLLECTION_UNCONNECTED_SKIP_PREFIX)

      left_ok = if start_pos.zero?
        true
      else
        prev_byte = raw.getbyte(start_pos - 1)
        start_byte = raw.getbyte(start_pos)
        if !start_byte.between?(48, 57) && (prev_byte.between?(48, 57) || (prev_byte.between?(97, 122) && start_byte.between?(65, 90)))
          true
        else
          before_down = down.byteslice(0...start_pos)
          COMPACT_COLLECTION_ADDITION_LEFT_CONNECTORS.any? do |conn|
            next false unless before_down.end_with?(conn)

            conn_start = start_pos - conn.bytesize
            next true if conn_start.zero?

            c_prev = raw.getbyte(conn_start - 1)
            c_start = raw.getbyte(conn_start)
            c_prev.between?(48, 57) || (c_prev.between?(97, 122) && c_start.between?(65, 90))
          end
        end
      end
      next unless left_ok

      after_raw = raw.byteslice(end_pos..)
      if trail_word
        after_down = after_down.byteslice(trail_word.bytesize..)
        after_raw = after_raw.byteslice(trail_word.bytesize..)
        end_pos += trail_word.bytesize
      end
      right_ok = after_down.empty? ||
        after_raw.getbyte(0).between?(48, 57) ||
        (raw.getbyte(end_pos - 1).between?(97, 122) && after_raw.getbyte(0).between?(65, 90)) ||
        compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        compact_all_metadata_tail?(after_down, after_raw)
      return true if right_ok
    end
    compact_connected_plural_work_match?(raw, down)
  end

  def compact_connected_plural_work_match?(raw, down)
    pos = 0
    len = down.bytesize
    while pos < len && (m = down.match(COMPACT_COLLECTION_CONNECTED_PLURAL_PATTERN, pos))
      start_pos = m.begin(0)
      end_pos = m.end(0)
      pos = start_pos + 1

      left_ok = start_pos.zero? ||
        raw.getbyte(start_pos - 1).between?(48, 57) ||
        (raw.getbyte(start_pos - 1).between?(97, 122) && raw.getbyte(start_pos).between?(65, 90))
      next unless left_ok

      after_down = down.byteslice(end_pos..)
      after_raw = raw.byteslice(end_pos..)
      if (trail_word = COMPACT_COLLECTION_TRAILING_WORDS.find { |w| after_down.start_with?(w) })
        after_down = after_down.byteslice(trail_word.bytesize..)
        after_raw = after_raw.byteslice(trail_word.bytesize..)
        end_pos += trail_word.bytesize
      end
      right_ok = after_down.empty? ||
        after_raw.getbyte(0).between?(48, 57) ||
        (raw.getbyte(end_pos - 1).between?(97, 122) && after_raw.getbyte(0).between?(65, 90)) ||
        compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        compact_all_metadata_tail?(after_down, after_raw)
      return true if right_ok
    end
    compact_connected_qualified_work_match?(raw, down)
  end

  def compact_connected_qualified_work_match?(raw, down)
    pos = 0
    len = down.bytesize
    mixed_case = raw.match?(/[A-Z]/) && raw.match?(/[a-z]/)
    while pos < len && (m = down.match(COMPACT_COLLECTION_CONNECTED_QUALIFIED_PATTERN, pos))
      start_pos = m.begin(0)
      end_pos = m.end(0)
      pos = start_pos + 1

      left_ok = start_pos.zero? ||
        raw.getbyte(start_pos - 1).between?(48, 57) ||
        (raw.getbyte(start_pos - 1).between?(97, 122) && raw.getbyte(start_pos).between?(65, 90))
      next unless left_ok

      conn = m[:conn]
      if %w[and with].include?(conn)
        after_conn_pos = start_pos + conn.bytesize
        camel_after_conn = mixed_case && raw.getbyte(after_conn_pos).between?(65, 90)
        next unless camel_after_conn || m[:article].present? || COMPACT_COLLECTION_QUAL_SET.include?(m[:mod])
      end

      after_down = down.byteslice(end_pos..)
      after_raw = raw.byteslice(end_pos..)
      if (trail_word = COMPACT_COLLECTION_TRAILING_WORDS.find { |w| after_down.start_with?(w) })
        after_down = after_down.byteslice(trail_word.bytesize..)
        after_raw = after_raw.byteslice(trail_word.bytesize..)
        end_pos += trail_word.bytesize
      end
      right_ok = after_down.empty? ||
        after_raw.getbyte(0).between?(48, 57) ||
        (raw.getbyte(end_pos - 1).between?(97, 122) && after_raw.getbyte(0).between?(65, 90)) ||
        compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        compact_all_metadata_tail?(after_down, after_raw)
      return true if right_ok
    end
    false
  end

  def compact_comic_label_token?(token)
    down = token.to_s.downcase
    return false unless down.bytesize.between?(2, 31) && down.match?(/\A[a-z0-9]+\z/)
    return true if UNAMBIGUOUS_COMIC_LABEL_AFFIXES.any? { |affix| down.start_with?(affix) || down.end_with?(affix) }
    return true if down.include?("cbr") && (
      UNAMBIGUOUS_COMIC_CBR_SUBSTRINGS.any? { |sub| down.include?(sub) } ||
      down.match?(UNAMBIGUOUS_COMIC_CBR_IMAGE_PATTERN)
    )

    if @book.audiobook?
      return true if compact_format_label_token?(
        down,
        core_components: COMIC_LABEL_CORE_COMPONENTS,
        modifier_components: COMIC_LABEL_MODIFIER_COMPONENTS,
        extra_modifier_pattern: COMIC_EXTRA_MODIFIER_TOKEN
      )

      return down.include?("cbr") && compact_format_label_token?(
        down,
        core_components: COMIC_SCAN_CBR_QUALIFIERS,
        modifier_components: COMIC_CBR_AUDIOBOOK_MODIFIERS,
        extra_core_pattern: COMIC_IMAGE_CORE_TOKEN,
        extra_modifier_pattern: COMIC_EXTRA_MODIFIER_TOKEN
      )
    end

    compact_format_label_token?(
      down,
      core_components: COMIC_LABEL_CORE_WITH_CBR_COMPONENTS,
      modifier_components: COMIC_LABEL_MODIFIER_COMPONENTS,
      extra_modifier_pattern: COMIC_EXTRA_MODIFIER_TOKEN
    )
  end

  def compact_audio_label_token?(token)
    down = token.to_s.downcase
    return false unless down.bytesize.between?(2, 31) && down.match?(/\A[a-z0-9]+\z/)
    if down.match?(/\A(?:\d{2,4}cbr|cbr\d{2,4})\z/)
      return !(@book.comicbook? && @parsed[:format] == :comicbook && down.delete("cbr").match?(PUBLICATION_YEAR_TOKEN))
    end
    return true if UNAMBIGUOUS_AUDIO_LABEL_AFFIXES.any? { |affix| down.start_with?(affix) || down.end_with?(affix) }

    compact_format_label_token?(
      down,
      core_components: AUDIO_LABEL_CORE_COMPONENTS,
      modifier_components: AUDIO_LABEL_MODIFIER_COMPONENTS,
      extra_modifier_pattern: AUDIO_LABEL_QUALITY_TOKEN
    )
  end

  def compact_ebook_label_token?(token)
    down = token.to_s.downcase
    return false unless down.bytesize.between?(2, 31) && down.match?(/\A[a-z0-9]+\z/)
    return true if UNAMBIGUOUS_EBOOK_LABEL_AFFIXES.any? { |affix| down.start_with?(affix) || down.end_with?(affix) }

    compact_format_label_token?(
      down,
      core_components: EBOOK_LABEL_CORE_COMPONENTS,
      modifier_components: EBOOK_LABEL_MODIFIER_COMPONENTS,
      extra_modifier_pattern: AUDIO_LABEL_QUALITY_TOKEN
    )
  end

  def compact_format_label_token?(down, core_components:, modifier_components:, extra_core_pattern: nil, extra_modifier_pattern: nil)
    len = down.bytesize
    dp = Array.new(len + 1, 0)
    dp[0] = 1
    pos = 0
    while pos < len
      state = dp[pos]
      if state.positive?
        rest = down.byteslice(pos..)
        core_components.each do |comp|
          next unless rest.start_with?(comp)

          dp[pos + comp.bytesize] |= 2
        end
        if extra_core_pattern && (extra_core_match = rest.match(extra_core_pattern))
          dp[pos + extra_core_match[0].bytesize] |= 2
        end
        modifier_components.each do |comp|
          next unless rest.start_with?(comp)

          dp[pos + comp.bytesize] |= state
        end
        if (digit_match = rest.match(AUDIO_LABEL_DIGIT_TOKEN))
          dp[pos + digit_match[0].bytesize] |= state
        end
        if extra_modifier_pattern && (extra_match = rest.match(extra_modifier_pattern))
          dp[pos + extra_match[0].bytesize] |= state
        end
      end
      pos += 1
    end
    (dp[len] & 2).positive?
  end

  def compact_sequence_marker_token?(token)
    raw_token = token.to_s
    return false unless raw_token.match?(/\A[[:alnum:]]+\z/)

    raw_lang_trimmed = raw_token.sub(COMPACT_UPPERCASE_LANGUAGE_SUFFIX, "")
    downcased = raw_lang_trimmed.downcase
    return true if matches_compact_sequence_prefix?(downcased, raw_candidate: raw_lang_trimmed)

    if raw_token.bytesize > 3 && raw_token.match?(COMPACT_UPPERCASE_TWO_LETTER_LANG)
      raw_lang_stripped = raw_token.byteslice(0...(raw_token.bytesize - 2))
      lang_stripped = raw_lang_stripped.downcase
      return true if matches_compact_sequence_prefix?(lang_stripped, raw_candidate: raw_lang_stripped)
    end

    stripped_edition, raw_stripped_edition = strip_compact_edition_affixes_with_raw(
      downcased, raw_lang_trimmed, suffixes: COMPACT_SEQUENCE_EDITION_SUFFIXES
    )
    return true if stripped_edition != downcased &&
      matches_compact_sequence_prefix?(stripped_edition, raw_candidate: raw_stripped_edition)

    frontier = [ [ downcased, raw_lang_trimmed ] ]
    seen = Set[downcased]
    10.times do
      next_frontier = []
      frontier.each do |stem, raw_stem|
        step_pairs = strip_compound_qualifier_candidates(stem).map do |cand|
          raw_cand = raw_stem && raw_stem.bytesize == stem.bytesize ? raw_stem.byteslice(0...cand.bytesize) : nil
          [ cand, raw_cand ]
        end + strip_compound_prefix_candidates(stem).map do |cand|
          raw_cand = raw_stem && raw_stem.bytesize == stem.bytesize ? raw_stem.byteslice((stem.bytesize - cand.bytesize)..) : nil
          [ cand, raw_cand ]
        end
        step_pairs.each do |candidate, raw_candidate|
          break if seen.size >= 64
          next unless seen.add?(candidate)
          return true if matches_compact_sequence_prefix?(candidate, raw_candidate: raw_candidate)

          candidate_stripped, raw_candidate_stripped = strip_compact_edition_affixes_with_raw(
            candidate, raw_candidate, suffixes: COMPACT_SEQUENCE_EDITION_SUFFIXES
          )
          return true if candidate_stripped != candidate &&
            matches_compact_sequence_prefix?(candidate_stripped, raw_candidate: raw_candidate_stripped)

          next_frontier << [ candidate, raw_candidate ]
        end
        break if seen.size >= 64
      end
      break if next_frontier.empty? || seen.size >= 64

      frontier = next_frontier
    end
    false
  end

  def strip_compact_edition_affixes_with_raw(stem, raw_stem, suffixes: COMPACT_BENIGN_EDITION_AFFIXES)
    suf_stripped = strip_compact_edition_suffixes(stem, suffixes: suffixes)
    pref_stripped = strip_compact_edition_prefixes(suf_stripped, prefixes: suffixes)
    return [ stem, raw_stem ] if pref_stripped == stem
    return [ pref_stripped, nil ] unless raw_stem && raw_stem.bytesize == stem.bytesize

    prefix_len = suf_stripped.bytesize - pref_stripped.bytesize
    [ pref_stripped, raw_stem.byteslice(prefix_len, pref_stripped.bytesize) ]
  end

  def strip_compact_edition_prefixes(stem, prefixes: COMPACT_BENIGN_EDITION_AFFIXES)
    current = stem
    6.times do
      prefix = prefixes.find do |word|
        current.start_with?(word) && current.bytesize > word.bytesize
      end
      break unless prefix

      next_stem = current.delete_prefix(prefix)
      if next_stem.start_with?("and") && next_stem.bytesize > 3
        after_and = next_stem.delete_prefix("and")
        if prefixes.any? { |word| after_and.start_with?(word) && after_and.bytesize > word.bytesize }
          next_stem = after_and
        end
      end
      current = next_stem
    end
    current
  end

  def strip_compact_edition_suffixes(stem, suffixes: COMPACT_BENIGN_EDITION_AFFIXES)
    current = stem
    6.times do
      suffix = suffixes.find do |word|
        current.end_with?(word) && current.bytesize > word.bytesize
      end
      break unless suffix

      yield suffix if block_given?
      next_stem = current.delete_suffix(suffix)
      if next_stem.end_with?("and") && next_stem.bytesize > 3
        before_and = next_stem.delete_suffix("and")
        if suffixes.any? { |word| before_and.end_with?(word) && before_and.bytesize > word.bytesize }
          next_stem = before_and
        end
      end
      current = next_stem
    end
    current
  end

  def compact_corroborated_series_entries
    return [] if corroborated_series_names.empty?

    @compact_corroborated_series_entries ||= begin
      by_compact = {}
      corroborated_series_names.each do |series_name|
        forms = normalized_series_forms(series_name)
        candidate_texts = [ series_name ] + SearchTitleVariantService.call(series_name)
        candidate_texts.uniq.each do |variant|
          normalized_series_forms(variant).each do |form|
            compact = ActiveSupport::Inflector.transliterate(form).downcase.gsub(/[^a-z0-9]/, "")
            next unless compact.bytesize >= 3

            by_compact[compact] ||= Set.new
            by_compact[compact].merge(forms)
          end
        end
      end
      by_compact.map { |compact, forms| [ compact, forms.to_a ] }.sort_by { |compact, _| -compact.bytesize }
    end
  end

  def parse_compact_single_position(token, allow_large_roman: false)
    return nil if token.nil? || token.empty? || token.bytesize > 15
    return [ token.to_i ] if token.match?(/\A\d{1,3}\z/)
    return [ COMPACT_CARDINAL_TO_INT[token] ] if COMPACT_CARDINAL_TO_INT.key?(token)

    if token.match?(/\A[ivxlcdm]+\z/) && (allow_large_roman || !COMPACT_SINGLE_LARGE_ROMAN.include?(token))
      nums = SequenceMarker.numbers("volume #{token}")
      return [ nums.first.to_i ] if nums.length == 1 && nums.first.to_i.positive?
    end

    nil
  end

  def compact_ordinal_edition_prefix_len(current, raw_current, prefixes: COMPACT_BENIGN_SERIES_AFFIXES)
    om = current.match(COMPACT_ORDINAL_PREFIX)
    return nil unless om

    ord_len = om[0].bytesize
    after_down = current.byteslice(ord_len..)
    after_raw = raw_current.byteslice(ord_len..)
    return ord_len if COMPACT_ORDINAL_EDITION_HEADS.any? { |word| after_down.start_with?(word) && prefixes.include?(word) }

    if after_down.start_with?("ed")
      after_ed_down = after_down.byteslice(2..)
      after_ed_raw = after_raw.byteslice(2..)
      if after_ed_down.empty? ||
        after_ed_raw.match?(/\A[0-9A-Z]/) ||
        extract_compact_series_unit(after_ed_down, raw_rest: after_ed_raw).first.present? ||
        prefixes.any? { |word| after_ed_down.start_with?(word) }
        return ord_len + 2
      end
    end
    nil
  end

  def compact_leading_two_letter_lang_valid?(cur_down, cur_raw, prefixes:)
    return false unless cur_down.bytesize > 2 && cur_down.match?(COMPACT_TWO_LETTER_LANG_PREFIX)

    after_lang_down = cur_down.byteslice(2..)
    after_lang_raw = cur_raw.byteslice(2..)
    next_byte = after_lang_raw.getbyte(0)
    if cur_raw.match?(COMPACT_LEADING_UPPER_LANG)
      (next_byte >= 48 && next_byte <= 57) ||
        after_lang_raw.match?(/\A[A-Z][a-z]/) ||
        prefixes.any? { |word| after_lang_down.start_with?(word) } ||
        extract_compact_series_unit(after_lang_down, raw_rest: after_lang_raw).first.present? ||
        extract_leading_alpha_position(after_lang_raw, allow_large_roman: false, allow_bare_upper_roman_tail: false).present?
    else
      next_byte >= 65 && next_byte <= 90 && (
        prefixes.any? { |word| after_lang_down.start_with?(word) } ||
        extract_compact_series_unit(after_lang_down, raw_rest: after_lang_raw).first.present?
      )
    end
  end

  def compact_intervening_series_prefix_remainders(rest, raw_rest, prefixes:)
    len = rest.bytesize
    return [] if len.zero? || len > 31

    incompatible = compact_book_incompatible_format_suffixes
    reachable = Array.new(len + 1, false)
    has_next = Array.new(len + 1, false)
    incompatible_at = Array.new(len + 1, false)
    reachable[0] = true
    pos = 0
    while pos < len
      if reachable[pos]
        cur_down = rest.byteslice(pos..)
        cur_raw = raw_rest.byteslice(pos..)
        if (ord_step = compact_ordinal_edition_prefix_len(cur_down, cur_raw, prefixes: prefixes))
          reachable[pos + ord_step] = true
          incompatible_at[pos + ord_step] ||= incompatible_at[pos]
          has_next[pos] = true
        end
        longest_prefix_len = nil
        unless prefixes.include?(cur_down)
          prefixes.each do |word|
            next unless cur_down.start_with?(word) && cur_down.bytesize > word.bytesize

            if longest_prefix_len.nil?
              longest_prefix_len = word.bytesize
            else
              prev_byte = cur_raw.getbyte(word.bytesize - 1)
              next_byte = cur_raw.getbyte(word.bytesize)
              camel_split = prev_byte >= 97 && prev_byte <= 122 && next_byte >= 65 && next_byte <= 90
              after_short = cur_down.byteslice(word.bytesize..)
              after_short_raw = cur_raw.byteslice(word.bytesize..)
              short_pos_tail = extract_leading_alpha_position(after_short_raw, allow_large_roman: false).present? ||
                parse_compact_single_position(after_short, allow_large_roman: false).present?
              next unless camel_split ||
                short_pos_tail ||
                prefixes.any? { |w2| after_short.start_with?(w2) && after_short.bytesize > w2.bytesize }
            end

            next_pos = pos + word.bytesize
            word_bad = if incompatible.include?(word)
              !COMPACT_AMBIGUOUS_IMPRINT_FORMATS.include?(word) ||
                !cur_raw.byteslice(0...word.bytesize).match?(/\A[A-Z][a-z]+\z/) ||
                !COMPACT_PUBLISHER_OR_GROUP_TAILS.any? { |pub_tail| cur_down.byteslice(word.bytesize..).start_with?(pub_tail) }
            else
              compact_conflicting_medium_token?(word)
            end
            step_bad = incompatible_at[pos] || word_bad
            reachable[next_pos] = true
            incompatible_at[next_pos] ||= step_bad
            has_next[pos] = true
            after_word = cur_down.byteslice(word.bytesize..)
            if after_word.start_with?("and") && after_word.bytesize > 3
              after_and = after_word.byteslice(3..)
              if prefixes.any? { |w2| after_and.start_with?(w2) && after_and.bytesize > w2.bytesize }
                reachable[next_pos + 3] = true
                incompatible_at[next_pos + 3] ||= step_bad
                has_next[next_pos] = true
              end
            end
          end
        end
        compact_leading_publisher_prefix_lens(cur_down, cur_raw).each do |pub_len|
          next unless pub_len < cur_down.bytesize

          pub_word = cur_down.byteslice(0...pub_len)
          pub_raw = cur_raw.byteslice(0...pub_len)
          reachable[pos + pub_len] = true
          incompatible_at[pos + pub_len] ||= incompatible_at[pos] || compact_imprint_has_incompatible_format?(pub_word, pub_raw)
          has_next[pos] = true
        end
        if cur_down.start_with?("ed") && cur_down.bytesize > 2
          after_ed_down = cur_down.byteslice(2..)
          after_ed_raw = cur_raw.byteslice(2..)
          if after_ed_raw.match?(/\A\d/) || extract_compact_series_unit(after_ed_down, raw_rest: after_ed_raw).first.present?
            reachable[pos + 2] = true
            incompatible_at[pos + 2] ||= incompatible_at[pos]
            has_next[pos] = true
          end
        end
        if cur_down.bytesize > 2 && cur_down.match?(COMPACT_TWO_LETTER_LANG_PREFIX) && !prefixes.include?(cur_down)
          next_byte = cur_raw.getbyte(2)
          lang_camel_split = cur_raw.getbyte(1) >= 97 && cur_raw.getbyte(1) <= 122 && next_byte >= 65 && next_byte <= 90
          if (longest_prefix_len.nil? || longest_prefix_len <= 3 || lang_camel_split) &&
            compact_leading_two_letter_lang_valid?(cur_down, cur_raw, prefixes: prefixes)
            reachable[pos + 2] = true
            incompatible_at[pos + 2] ||= incompatible_at[pos]
            has_next[pos] = true
          end
        end
      end
      pos += 1
    end

    remainders = []
    (len - 1).downto(1) do |idx|
      next unless reachable[idx] && !has_next[idx]

      remainders << [ rest.byteslice(idx..), raw_rest.byteslice(idx..), incompatible_at[idx] ]
    end
    remainders
  end

  def compact_series_prefix_variants(down, raw_group, prefixes:, series_entries:)
    len = down.bytesize
    return [ [ down, raw_group, false ] ] if len > 31

    incompatible = compact_book_incompatible_format_suffixes
    reachable = Array.new(len + 1, false)
    incompatible_at = Array.new(len + 1, false)
    reachable[0] = true
    pos = 0
    while pos < len
      if reachable[pos]
        cur_down = down.byteslice(pos..)
        cur_raw = raw_group.byteslice(pos..)
        if (rev_match = cur_down.match(COMPACT_REVISION_PREFIX)) && cur_down.bytesize >= rev_match[0].bytesize + 3
          reachable[pos + rev_match[0].bytesize] = true
          incompatible_at[pos + rev_match[0].bytesize] ||= incompatible_at[pos]
        end
        if (br_match = cur_down.match(COMPACT_BITRATE_PREFIX)) && cur_down.bytesize >= br_match[0].bytesize + 3
          reachable[pos + br_match[0].bytesize] = true
          incompatible_at[pos + br_match[0].bytesize] ||= incompatible_at[pos]
        end
        longest_prefix_len = nil
        prefixes.each do |word|
          next unless cur_down.start_with?(word) && cur_down.bytesize > word.bytesize

          if longest_prefix_len.nil?
            longest_prefix_len = word.bytesize
          else
            prev_byte = cur_raw.getbyte(word.bytesize - 1)
            next_byte = cur_raw.getbyte(word.bytesize)
            camel_split = prev_byte >= 97 && prev_byte <= 122 && next_byte >= 65 && next_byte <= 90
            after_short = cur_down.byteslice(word.bytesize..)
            next unless camel_split ||
              prefixes.any? { |w2| after_short.start_with?(w2) && after_short.bytesize > w2.bytesize } ||
              compact_series_prefix_match?(after_short)
          end

          next_pos = pos + word.bytesize
          step_bad = incompatible_at[pos] || incompatible.include?(word) || compact_conflicting_medium_token?(word)
          reachable[next_pos] = true
          incompatible_at[next_pos] ||= step_bad
          after_word = cur_down.byteslice(word.bytesize..)
          if after_word.start_with?("and") && after_word.bytesize > 3
            after_and = after_word.byteslice(3..)
            if prefixes.any? { |w2| after_and.start_with?(w2) && after_and.bytesize > w2.bytesize }
              reachable[next_pos + 3] = true
              incompatible_at[next_pos + 3] ||= step_bad
            end
          end
        end
        if cur_down.bytesize > 2 && cur_down.match?(COMPACT_TWO_LETTER_LANG_PREFIX)
          after_lang_down = cur_down.byteslice(2..)
          after_lang_raw = cur_raw.byteslice(2..)
          next_byte = after_lang_raw.getbyte(0)
          lang_camel_split = cur_raw.getbyte(1) >= 97 && cur_raw.getbyte(1) <= 122 && next_byte >= 65 && next_byte <= 90
          if longest_prefix_len.nil? || longest_prefix_len <= 3 || lang_camel_split
            starts_series = compact_series_prefix_match?(after_lang_down)
            starts_prefix = prefixes.any? { |word| after_lang_down.start_with?(word) && after_lang_down.bytesize > word.bytesize }
            lang_ok = if cur_raw.match?(COMPACT_LEADING_UPPER_LANG)
              starts_series || starts_prefix || (next_byte >= 48 && next_byte <= 57) || after_lang_raw.match?(/\A[A-Z][a-z]/)
            else
              next_byte >= 65 && next_byte <= 90 && (starts_series || starts_prefix)
            end
            if lang_ok
              reachable[pos + 2] = true
              incompatible_at[pos + 2] ||= incompatible_at[pos]
            end
          end
        end
      end
      pos += 1
    end

    variants = []
    0.upto(len - 1) do |idx|
      next unless reachable[idx]

      variants << [ down.byteslice(idx..), raw_group.byteslice(idx..), incompatible_at[idx] ]
    end
    variants
  end

  def extract_compact_leading_tech_remainder(digits, tail, raw_tail)
    return nil if digits.start_with?("0") || tail.nil? || tail.empty?

    if (tm = tail.match(COMPACT_LEADING_TECH_UNIT))
      unit = tm[0].downcase
      valid = if unit == "khz"
        COMPACT_STANDARD_KHZ_RATES.include?(digits)
      elsif unit == "hz"
        COMPACT_STANDARD_SAMPLE_RATES.include?(digits)
      elsif unit.start_with?("bit")
        COMPACT_STANDARD_BIT_DEPTHS.include?(digits)
      elsif unit == "kbps" || unit == "kbit"
        digits.length.between?(2, 4)
      else
        true
      end
      return [ tail.byteslice(tm[0].bytesize..), raw_tail.byteslice(tm[0].bytesize..) ] if valid
    end
    if COMPACT_SUPPORTED_SHORT_BITRATES.include?(digits) && tail.start_with?("k")
      return [ tail.byteslice(1..), raw_tail.byteslice(1..) ]
    end
    nil
  end

  def compact_recognized_rate_for_unit?(digits, tail, raw_tail)
    return false if digits.start_with?("0")
    return false unless compact_direct_tech_tail?(tail, raw_tail, digits: digits)

    if tail.match?(/\A(?:kbps|kbit)/i)
      COMPACT_SUPPORTED_SHORT_BITRATES.include?(digits)
    elsif tail.match?(/\Akhz/i)
      COMPACT_STANDARD_KHZ_RATES.include?(digits)
    elsif tail.match?(/\Ahz/i)
      COMPACT_STANDARD_SAMPLE_RATES.include?(digits)
    elsif tail.match?(/\Abits?/i)
      COMPACT_STANDARD_BIT_DEPTHS.include?(digits)
    elsif tail.start_with?("k")
      COMPACT_SUPPORTED_SHORT_BITRATES.include?(digits)
    else
      true
    end
  end

  def classify_compact_series_rest(raw_rest, raw_rest_orig, expected:, series_forms:, affixes:, allow_match:, depth: 0, skip_intervening: false, allow_imprint: true)
    return nil if raw_rest.empty?
    return :conflict if depth >= 16

    if !skip_intervening && compact_ordinal_edition_prefix_len(raw_rest, raw_rest_orig, prefixes: affixes)
      best = nil
      compact_intervening_series_prefix_remainders(raw_rest, raw_rest_orig, prefixes: affixes).each do |rem_down, rem_raw, bad_format|
        return :conflict if bad_format

        status = classify_compact_series_rest(
          rem_down, rem_raw,
          expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match, depth: depth + 1, skip_intervening: true
        )
        return :conflict if status == :conflict
        best = :match if status == :match
        best ||= status
      end
      return best
    end

    unit_prefix, after_unit = extract_compact_series_unit(raw_rest, raw_rest: raw_rest_orig)
    starts_with_volume_unit = unit_prefix.present?
    raw_after_unit = unit_prefix ? raw_rest_orig.byteslice(unit_prefix.bytesize..) : raw_rest_orig
    if !skip_intervening && !starts_with_volume_unit && !after_unit.match?(/\A\d/) &&
      extract_leading_alpha_position(raw_after_unit, allow_large_roman: false).nil?
      remainders = compact_intervening_series_prefix_remainders(raw_rest, raw_rest_orig, prefixes: affixes)
      if remainders.any?
        best = nil
        remainders.each do |rem_down, rem_raw, bad_format|
          return :conflict if bad_format

          prefix_len = raw_rest.bytesize - rem_down.bytesize
          rem_allow_imprint = allow_imprint && !(prefix_len == 3 && rem_down.start_with?("nabridged"))
          status = classify_compact_series_rest(
            rem_down, rem_raw,
            expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match, depth: depth + 1, skip_intervening: true, allow_imprint: rem_allow_imprint
          )
          return :conflict if status == :conflict
          best = :match if status == :match
          best ||= status
        end
        return best if best
        return nil if compact_leading_publisher_prefix_lens(raw_rest, raw_rest_orig).any?
      end
    end

    return :conflict if !starts_with_volume_unit && compact_sequence_marker_token?(raw_rest_orig)

    if (lead_digits = after_unit.match(/\A(\d+)(.*)\z/))
      digits = lead_digits[1]
      tail = lead_digits[2]
      raw_tail = raw_after_unit.byteslice(digits.bytesize..)
      if digits.length == 4 && digits.match?(PUBLICATION_YEAR_TOKEN) && !compact_bitrate_unit_tail?(tail, raw_tail)
        return :conflict if tail.present? && (
          compact_tail_has_continuation_conflict?(tail, raw_tail) ||
          compact_tail_has_incompatible_format?(tail, raw_tail, suffixes: affixes)
        )

        if unit_prefix.nil? && tail.present? &&
          !compact_benign_tail?(tail, raw_tail: raw_tail, suffixes: affixes) &&
          !compact_all_metadata_tail?(tail, raw_tail)
          return classify_compact_series_rest(
            tail, raw_tail,
            expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match, depth: depth + 1, allow_imprint: allow_imprint
          )
        end
        return nil
      end

      if unit_prefix.nil? && digits.length >= 5 && digits.match?(COMPACT_LEADING_PUBLICATION_YEAR)
        after_yr_down = after_unit.byteslice(4..)
        after_yr_raw = raw_after_unit.byteslice(4..)
        if compact_ordinal_edition_prefix_len(after_yr_down, after_yr_raw, prefixes: affixes) ||
          after_yr_down.match?(COMPACT_LEADING_BITRATE_METADATA) ||
          after_yr_down.match?(COMPACT_LEADING_SHORT_BITRATE)
          return :conflict if compact_tail_has_continuation_conflict?(after_yr_down, after_yr_raw, allow_lowercase_lang_year: true)

          unless compact_benign_tail?(after_yr_down, raw_tail: after_yr_raw, suffixes: affixes) ||
            compact_all_metadata_tail?(after_yr_down, after_yr_raw)
            return classify_compact_series_rest(
              after_yr_down, after_yr_raw,
              expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match, depth: depth + 1
            )
          end
          return nil
        end
      end

      allow_rate_split = unit_prefix.present? ||
        digits.start_with?("0") ||
        digits.length >= 4 ||
        (tail.match?(/\Abits?/i) && !COMPACT_STANDARD_BIT_DEPTHS.include?(digits)) ||
        (tail.match?(/\Akhz/i) && !COMPACT_STANDARD_KHZ_RATES.include?(digits)) ||
        (digits.length >= 3 && !tail.match?(/\A(?:hz|khz|bits?)/i) && !COMPACT_SUPPORTED_SHORT_BITRATES.include?(digits))
      if allow_rate_split &&
        (br_offset = compact_split_trailing_rate_offset(digits, tail, raw_tail))
        before_br = digits.byteslice(0...br_offset)
        before_br_ok = before_br.present? && (
          before_br.sub(/\A0+(?=\d)/, "").length <= 3 ||
          (before_br.length >= 5 && before_br.match?(COMPACT_DIGITS_END_WITH_PUBLICATION_YEAR) &&
            before_br.byteslice(0...(before_br.bytesize - 4)).sub(/\A0+(?=\d)/, "").length <= 3)
        )
        if before_br_ok
          digits = before_br
          tail = after_unit.byteslice(before_br.bytesize..)
          raw_tail = raw_after_unit.byteslice(before_br.bytesize..)
        end
      end
      if digits.length >= 5 && !compact_bitrate_unit_tail?(tail, raw_tail) &&
        (yr_m = digits.match(COMPACT_DIGITS_END_WITH_PUBLICATION_YEAR))
        before_yr = digits.byteslice(0...yr_m.byteoffset(0).first)
        if before_yr.present? && before_yr.sub(/\A0+(?=\d)/, "").length <= 3 &&
          (unit_prefix.present? || before_yr.start_with?("0") || before_yr.length <= 2)
          digits = before_yr
          tail = after_unit.byteslice(before_yr.bytesize..)
          raw_tail = raw_after_unit.byteslice(before_yr.bytesize..)
        end
      end

      if unit_prefix.nil? && !digits.start_with?("0") && compact_direct_tech_tail?(tail, raw_tail, digits: digits)
        return :conflict if compact_tail_has_continuation_conflict?(after_unit, raw_after_unit, allow_lowercase_lang_year: true)

        if (tech_rem = extract_compact_leading_tech_remainder(digits, tail, raw_tail))
          after_tech_down, after_tech_raw = tech_rem
          if after_tech_down.present? &&
            !compact_benign_tail?(after_tech_down, raw_tail: after_tech_raw, suffixes: affixes) &&
            !compact_all_metadata_tail?(after_tech_down, after_tech_raw)
            return classify_compact_series_rest(
              after_tech_down, after_tech_raw,
              expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match, depth: depth + 1
            )
          end
        end
        return nil
      end

      if unit_prefix.nil? && (tech_rem = extract_compact_leading_tech_remainder(digits, tail, raw_tail))
        after_tech_down, after_tech_raw = tech_rem
        if after_tech_down.present?
          trailing_status = classify_compact_series_rest(
            after_tech_down, after_tech_raw,
            expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match, depth: depth + 1
          )
          return trailing_status if trailing_status
        end
      end

      significant = digits.sub(/\A0+(?=\d)/, "")
      if significant.length > 3
        stripped_num = strip_compact_series_suffixes(after_unit, suffixes: affixes, raw_stem: raw_after_unit)
        stripped_sig = stripped_num.sub(/\A0+(?=\d)/, "")
        unless stripped_num.match?(/\A\d+\z/) && stripped_sig.length <= 3
          return :conflict if unit_prefix.present? || compact_tail_has_continuation_conflict?(after_unit, raw_after_unit)
          return nil
        end

        digits = stripped_num
        significant = stripped_sig
        tail = ""
        raw_tail = ""
      end

      stripped_after_unit = strip_compact_series_suffixes(after_unit, suffixes: affixes, raw_stem: raw_after_unit)
      lang_year_tail = raw_tail&.match?(/\A(?:EN|DE)(?:1[4-9]\d{2}|20\d{2})\z/)
      return :conflict if (!lang_year_tail && exact_collection_range_token?(after_unit)) || exact_collection_range_token?(stripped_after_unit)
      return :conflict if tail.present? && (
        compact_tail_has_continuation_conflict?(tail, raw_tail) ||
        (!after_unit.match?(/\A\d+\z/) && !lang_year_tail && compact_sequence_number_suffix?(after_unit))
      )
      return :conflict if stripped_after_unit != digits && compact_sequence_number_suffix?(stripped_after_unit)

      pos_tuple = [ significant.to_i ]
      if expected.present?
        return :conflict if expected == UNPARSEABLE_SERIES_POSITION || pos_tuple != expected
      else
        return :conflict unless pos_tuple == [ 0 ] || pos_tuple == [ 1 ]
        return :conflict if record_compact_series_observation(pos_tuple, series_forms)
      end
      if tail.present? && (compact_conflicting_medium_token?(tail) || compact_tail_has_incompatible_format?(tail, raw_tail, suffixes: affixes) || !compact_allowed_series_tail?(tail, raw_tail, suffixes: affixes))
        return :conflict
      end
      return allow_match ? :match : :matched_non_benign
    end

    if (alpha_parsed = extract_leading_alpha_position(
      raw_after_unit,
      allow_large_roman: unit_prefix.present?,
      allow_single_upper_roman_tail: unit_prefix.present? && COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit_prefix),
      allow_bare_vx_roman_tail: true,
      allow_lower_roman: true,
      allow_single_lower_roman_tail: unit_prefix.present? && COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit_prefix),
      allow_lower_cardinal_tail: true
    ))
      pos_tuple, alpha_tail, alpha_tail_raw = alpha_parsed
      alpha_lang_year_tail = alpha_tail_raw&.match?(/\A(?:EN|DE)(?:1[4-9]\d{2}|20\d{2})\z/)
      if alpha_tail.present? && (
        compact_tail_has_continuation_conflict?(alpha_tail, alpha_tail_raw) ||
        (!alpha_lang_year_tail && compact_sequence_number_suffix?(after_unit))
      )
        return :conflict
      end
      if expected.present?
        return :conflict if expected == UNPARSEABLE_SERIES_POSITION || pos_tuple != expected
      else
        return :conflict unless pos_tuple == [ 0 ] || pos_tuple == [ 1 ]
        return :conflict if record_compact_series_observation(pos_tuple, series_forms)
      end
      if alpha_tail.present? && (compact_conflicting_medium_token?(alpha_tail) || compact_tail_has_incompatible_format?(alpha_tail, alpha_tail_raw, suffixes: affixes) || !compact_allowed_series_tail?(alpha_tail, alpha_tail_raw, suffixes: affixes))
        return :conflict
      end
      return allow_match ? :match : :matched_non_benign
    end

    return :conflict if !starts_with_volume_unit && compact_tail_has_continuation_conflict?(raw_rest, raw_rest_orig, allow_single_range_roman: false)
    return :conflict if compact_benign_tail?(raw_rest, raw_tail: raw_rest_orig, suffixes: affixes) &&
      compact_tail_has_incompatible_format?(raw_rest, raw_rest_orig, suffixes: affixes)

    rest = strip_compact_series_suffixes(raw_rest, suffixes: affixes, raw_stem: raw_rest_orig)
    return nil if rest.empty?

    u2, rest = extract_compact_series_unit(rest)
    return nil if rest.match?(PUBLICATION_YEAR_TOKEN)
    return :conflict if exact_collection_range_token?(rest)

    pos_tuple = parse_compact_single_position(rest, allow_large_roman: u2.present?)
    return :conflict if pos_tuple.nil? && compact_sequence_number_suffix?(rest)
    return :conflict if pos_tuple.nil? && compact_warning_prefix_before_alpha_position?(raw_rest, raw_rest_orig)
    if pos_tuple.nil? && allow_imprint
      if (imprint_match = raw_rest.match(COMPACT_SERIES_IMPRINT_POSITION_PATTERN))
        imprint = imprint_match[:imprint]
        num = imprint_match[:num]
        imprint_tail = imprint_match[:tail]
        raw_imprint = raw_rest_orig&.byteslice(0...imprint.bytesize)
        raw_imprint_tail = raw_rest_orig&.byteslice((imprint.bytesize + num.bytesize)..)
        return :conflict if compact_imprint_has_incompatible_format?(imprint, raw_imprint)
        if !compact_benign_tail?(imprint, raw_tail: raw_imprint, suffixes: COMPACT_BENIGN_SERIES_AFFIXES) &&
            (disqualifying_word?(imprint, active_scene_group_disqualifying_words) ||
              disqualifying_raw_token?(raw_imprint || imprint, active_scene_group_disqualifying_words))
          return :conflict
        end

        if num.length == 4 && num.match?(PUBLICATION_YEAR_TOKEN) && imprint_tail.present?
          if compact_conflicting_medium_token?(imprint_tail) ||
              compact_tail_has_incompatible_format?(imprint_tail, raw_imprint_tail, suffixes: affixes)
            return :conflict
          end
          unless compact_benign_tail?(imprint_tail, raw_tail: raw_imprint_tail, suffixes: affixes) ||
              compact_all_metadata_tail?(imprint_tail, raw_imprint_tail)
            year_tail_status = classify_compact_series_rest(
              imprint_tail, raw_imprint_tail,
              expected: expected, series_forms: series_forms, affixes: affixes, allow_match: false, depth: depth + 1, allow_imprint: false
            )
            return :conflict if year_tail_status == :conflict
            return :matched_non_benign if year_tail_status == :matched_non_benign || year_tail_status == :match
          end
        end
        ordinal_imprint_tail = (ord = imprint_tail.match(/\A(?:st|nd|rd|th)(.*)\z/)) &&
          (ord[1].empty? || compact_allowed_series_tail?(ord[1], raw_imprint_tail&.byteslice(2..), suffixes: affixes))
        unless compact_digit_bearing_format_split?(imprint, num, imprint_tail, raw_imprint_tail) ||
            compact_distinct_imprint_revision?(imprint, raw_imprint, num) ||
            (num.length == 4 && num.match?(PUBLICATION_YEAR_TOKEN)) ||
            ordinal_imprint_tail ||
            compact_direct_tech_tail?(imprint_tail, raw_imprint_tail, digits: num)
          after_imprint_down = raw_rest.byteslice(imprint.bytesize..)
          after_imprint_raw = raw_rest_orig ? raw_rest_orig.byteslice(imprint.bytesize..) : after_imprint_down
          imprint_status = classify_compact_series_rest(
            after_imprint_down, after_imprint_raw,
            expected: expected, series_forms: series_forms, affixes: affixes, allow_match: false, depth: depth + 1, allow_imprint: false
          )
          return :conflict if imprint_status == :conflict
          return :matched_non_benign if imprint_status == :matched_non_benign || imprint_status == :match
        end
      end
      if raw_rest_orig && raw_rest_orig.bytesize == raw_rest.bytesize && raw_rest_orig.match?(/\A[A-Za-z0-9]+\z/)
        idx = 2
        limit = raw_rest_orig.bytesize
        while idx < limit
          prev_b = raw_rest_orig.getbyte(idx - 1)
          cur_b = raw_rest_orig.getbyte(idx)
          camel_boundary = prev_b.between?(97, 122) && cur_b.between?(65, 90)
          acronym_boundary = !camel_boundary &&
            prev_b.between?(65, 90) &&
            cur_b.between?(65, 90) &&
            (
              (idx <= 6 && raw_rest_orig.byteslice(0...idx).match?(/\A[A-Z]{2,6}\z/)) ||
              (idx > 6 && idx <= 16 && raw_rest_orig.byteslice(0...idx).match?(/\A[A-Z]+\z/) &&
                compact_imprint_has_incompatible_format?(raw_rest.byteslice(0...idx), raw_rest_orig.byteslice(0...idx)))
            )
          if camel_boundary || acronym_boundary
            after_alpha_down = raw_rest.byteslice(idx..)
            after_alpha_raw = raw_rest_orig.byteslice(idx..)
            alpha_candidate = if camel_boundary
              extract_leading_alpha_position(
                after_alpha_raw,
                allow_large_roman: false,
                allow_bare_vx_roman_tail: true,
                allow_lower_roman: false,
                allow_lower_cardinal_tail: false
              ).present? || (
                (after_alpha_raw == after_alpha_raw.upcase || after_alpha_raw.match?(/\A[A-Z][a-z]+\z/)) &&
                parse_compact_single_position(after_alpha_down, allow_large_roman: false).present?
              )
            else
              after_alpha_raw.match?(COMPACT_ACRONYM_IMPRINT_ROMAN_TAIL) ||
                ((after_alpha_raw == "I" || after_alpha_raw == "V" || after_alpha_raw == "X") &&
                  !compact_allowed_series_tail?(raw_rest, raw_rest_orig, suffixes: COMPACT_BROAD_SERIES_AFFIXES) &&
                  !COMPACT_ACRONYM_TERMINAL_ROMAN_EXCLUSIONS.include?(raw_rest)) ||
                compact_acronym_roman_meta_candidate?(after_alpha_down, after_alpha_raw, raw_rest, raw_rest_orig, idx) ||
                compact_acronym_roman_upper_title_candidate?(after_alpha_down, after_alpha_raw, raw_rest, raw_rest_orig, idx) ||
                (after_alpha_raw.bytesize >= 3 && after_alpha_raw.getbyte(1).between?(97, 122) &&
                  extract_leading_alpha_position(
                    after_alpha_raw,
                    allow_large_roman: false,
                    allow_bare_vx_roman_tail: false,
                    allow_lower_roman: false,
                    allow_lower_cardinal_tail: false
                  ).present?)
            end
            if alpha_candidate
              prefix_word = raw_rest.byteslice(0...idx)
              prefix_raw = raw_rest_orig.byteslice(0...idx)
              return :conflict if disqualifying_word?(prefix_word, active_scene_group_disqualifying_words) ||
                compact_imprint_has_incompatible_format?(prefix_word, prefix_raw)

              alpha_status = classify_compact_series_rest(
                after_alpha_down, after_alpha_raw,
                expected: expected, series_forms: series_forms, affixes: affixes, allow_match: false, depth: depth + 1, allow_imprint: false
              )
              return :conflict if alpha_status == :conflict
              return :matched_non_benign if alpha_status == :matched_non_benign || alpha_status == :match
            end
          end
          idx += 1
        end
      end
    end
    return nil if pos_tuple.nil?

    if expected.nil?
      return :conflict unless pos_tuple == [ 0 ] || pos_tuple == [ 1 ]
      return :conflict if record_compact_series_observation(pos_tuple, series_forms)
      return allow_match ? :match : :matched_non_benign
    end
    return :conflict if expected == UNPARSEABLE_SERIES_POSITION || pos_tuple != expected

    allow_match ? :match : :matched_non_benign
  end

  def compact_digit_bearing_format_split?(imprint, num, imprint_tail, raw_imprint_tail)
    full_after = "#{num}#{imprint_tail}"
    raw_after = "#{num}#{raw_imprint_tail}"
    format_digit = if imprint.end_with?("azw", "mp")
      "3"
    elsif imprint.end_with?("fb")
      "2"
    elsif imprint.end_with?("cb")
      "7"
    elsif imprint.end_with?("kf")
      "8"
    end
    if format_digit && full_after.start_with?(format_digit)
      rest_down = full_after.byteslice(1..)
      rest_raw = raw_after.byteslice(1..)
      return true if rest_down.empty? ||
        compact_allowed_series_tail?(rest_down, rest_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        rest_down.match?(PUBLICATION_YEAR_TOKEN) ||
        compact_leading_year_tail?(rest_raw)
    end
    if imprint.end_with?("m") && full_after.match?(/\A4[ab]/)
      after_ext = full_after.byteslice(2..)
      after_ext_raw = raw_after.byteslice(2..)
      return true if after_ext.empty? ||
        compact_allowed_series_tail?(after_ext, after_ext_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        after_ext.match?(PUBLICATION_YEAR_TOKEN) ||
        compact_leading_year_tail?(after_ext_raw)
    end

    false
  end

  def compact_acronym_roman_meta_candidate?(after_alpha_down, after_alpha_raw, raw_rest, raw_rest_orig, idx)
    return false unless (m = after_alpha_raw.match(COMPACT_ACRONYM_ROMAN_META_TAIL))

    rom = m[:rom]
    meta = m[:meta]
    meta_down = meta.downcase
    return false if compact_allowed_series_tail?(raw_rest, raw_rest_orig, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    return false if compact_upper_roman_word_excluded?(after_alpha_down, after_alpha_raw)
    if rom.bytesize == 1 && (
      COMPACT_ACRONYM_TERMINAL_ROMAN_EXCLUSIONS.include?(raw_rest.byteslice(0...(idx + 1))) ||
      (rom == "I" && compact_single_i_ordinary_word?(after_alpha_down, after_alpha_raw))
    )
      return false
    end
    return true if compact_allowed_series_tail?(meta_down, meta, suffixes: COMPACT_BROAD_SERIES_AFFIXES)

    if rom.bytesize >= 2 && rom.end_with?("I")
      short_rom = rom.byteslice(0...(rom.bytesize - 1))
      short_meta = after_alpha_raw.byteslice(short_rom.bytesize..)
      short_meta_down = short_meta.downcase
      if short_rom.bytesize == 1 && COMPACT_ACRONYM_TERMINAL_ROMAN_EXCLUSIONS.include?(raw_rest.byteslice(0...(idx + 1)))
        return false
      end

      return compact_allowed_series_tail?(short_meta_down, short_meta, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    end

    false
  end

  def compact_book_incompatible_format_suffixes
    @compact_book_incompatible_format_suffixes ||= if @book.audiobook?
      COMPACT_AUDIO_INCOMPATIBLE_FORMAT_SUFFIXES
    elsif @book.comicbook?
      COMPACT_COMIC_INCOMPATIBLE_FORMAT_SUFFIXES
    else
      COMPACT_EBOOK_INCOMPATIBLE_FORMAT_SUFFIXES
    end
  end

  def compact_tail_has_incompatible_format?(tail, raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    return false if tail.nil? || tail.empty?

    incompatible = compact_book_incompatible_format_suffixes
    padded = "0#{tail}"
    raw_padded = raw_tail ? "0#{raw_tail}" : nil
    found_incompatible = false
    strip_compact_series_suffixes(padded, suffixes: suffixes, raw_stem: raw_padded) do |peeled|
      found_incompatible = true if incompatible.include?(peeled)
    end
    found_incompatible
  end

  def compact_imprint_has_incompatible_format?(imprint, raw_imprint)
    return false if imprint.nil? || imprint.empty?
    return true if compact_conflicting_medium_token?(imprint)

    incompatible = compact_book_incompatible_format_suffixes
    return true if incompatible.include?(imprint)

    cur = imprint
    cur_raw = raw_imprint
    4.times do
      if (fmt = incompatible.find { |word| cur.bytesize > word.bytesize && cur.end_with?(word) })
        start_idx = cur.bytesize - fmt.bytesize
        raw_fmt = cur_raw&.byteslice(start_idx..)
        if raw_fmt && ((raw_fmt == raw_fmt.upcase && raw_fmt.match?(/[A-Z]/)) ||
            (!COMPACT_AMBIGUOUS_IMPRINT_FORMATS.include?(fmt) &&
              cur_raw.getbyte(start_idx - 1).between?(97, 122) &&
              cur_raw.getbyte(start_idx).between?(65, 90)))
          return true
        end
      end

      suffix = COMPACT_BROAD_SERIES_AFFIXES.find { |word| cur.bytesize > word.bytesize && cur.end_with?(word) }
      break unless suffix

      next_len = cur.bytesize - suffix.bytesize
      cur = cur.byteslice(0...next_len)
      cur_raw = cur_raw&.byteslice(0...next_len)
      return true if incompatible.include?(cur) &&
        (!COMPACT_AMBIGUOUS_IMPRINT_FORMATS.include?(cur) || (cur_raw && cur_raw == cur_raw.upcase && cur_raw.match?(/[A-Z]/)))
    end
    false
  end

  def compact_conflicting_medium_token?(token)
    (!@book.audiobook? && compact_audio_label_token?(token)) ||
      (!@book.ebook? && compact_ebook_label_token?(token)) ||
      (!@book.comicbook? && compact_comic_label_token?(token))
  end

  def compact_vf_qualifier?(down, raw_str)
    return false unless down.start_with?("vf")
    return true if down == "vf" || down.match?(/\Avf[fiqb2](?:\d|\z)/)

    rem_start = down.match?(/\Avf[fiqb]/) ? 3 : 2
    rem_down = down.byteslice(rem_start..)
    rem_raw = raw_str&.byteslice(rem_start..)
    return true if rem_down.empty? ||
      rem_down.match?(/\A\d/) ||
      compact_allowed_series_tail?(rem_down, rem_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
      compact_all_metadata_tail?(rem_down, rem_raw)

    if down.start_with?("vfii")
      after_vfii = rem_down.byteslice(1..)
      after_vfii_raw = rem_raw&.byteslice(1..)
      return true if after_vfii.empty? ||
        compact_allowed_series_tail?(after_vfii, after_vfii_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    end
    false
  end

  def compact_single_v_ordinary_word?(down, raw_str)
    compact_upper_roman_word_excluded?(down, raw_str) ||
      compact_viable_affix_prefix?(down, raw_str, min_bytesize: 1) ||
      compact_vf_qualifier?(down, raw_str) ||
      down.start_with?("vbr", "vlad", "vlog") ||
      down.match?(/\A(?:ver\d|version|vol\d|volume|vie(?:\d|\z)|vietnamese)/)
  end

  def compact_single_upper_roman_title_valid?(rom, title, after_down, after_raw, full_down, acronym_len)
    return false if title.bytesize < 4
    return false if acronym_len.positive? && COMPACT_ACRONYM_TERMINAL_ROMAN_EXCLUSIONS.include?(full_down.byteslice(0...(acronym_len + 1)))

    case rom
    when "V"
      !compact_single_v_ordinary_word?(after_down, after_raw)
    when "X"
      !compact_upper_roman_word_excluded?(after_down, after_raw) && !after_down.start_with?("xpost", "xvid", "xray", "xml", "xhtml", "xmas")
    when "I"
      !compact_single_i_ordinary_word?(after_down, after_raw)
    else
      false
    end
  end

  def compact_acronym_roman_upper_title_candidate?(after_alpha_down, after_alpha_raw, raw_rest, raw_rest_orig, idx)
    return false unless (m = after_alpha_raw.match(COMPACT_ACRONYM_ROMAN_UPPER_TITLE_TAIL))
    return false if COMPACT_UPPER_ROMAN_MEDIAL_WORD_EXCLUSIONS.include?(raw_rest.sub(/\d+\z/, ""))

    rom = m[:rom]
    title = m[:title]
    return false if compact_allowed_series_tail?(raw_rest, raw_rest_orig, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    return false if compact_upper_roman_word_excluded?(after_alpha_down, after_alpha_raw)
    if rom.bytesize == 1 && !compact_single_upper_roman_title_valid?(rom, title, after_alpha_down, after_alpha_raw, raw_rest, idx)
      return false
    end
    if rom.end_with?("I") && compact_allowed_series_tail?(
      after_alpha_down.byteslice((rom.bytesize - 1)..),
      after_alpha_raw.byteslice((rom.bytesize - 1)..),
      suffixes: COMPACT_BROAD_SERIES_AFFIXES
    )
      return false
    end

    true
  end

  def compact_warning_prefix_before_alpha_position?(raw_rest, raw_rest_orig)
    return false if raw_rest.bytesize < 5

    active_scene_group_warning_prefixes.any? do |warn_word|
      next false unless raw_rest.start_with?(warn_word) && raw_rest.bytesize > warn_word.bytesize

      after_down = raw_rest.byteslice(warn_word.bytesize..)
      after_raw = raw_rest_orig ? raw_rest_orig.byteslice(warn_word.bytesize..) : after_down
      parse_compact_single_position(after_down, allow_large_roman: false).present? ||
        extract_leading_alpha_position(
          after_raw,
          allow_large_roman: false,
          allow_bare_vx_roman_tail: true,
          allow_lower_roman: true,
          allow_lower_cardinal_tail: true
        ).present?
    end
  end

  def active_scene_group_warning_prefixes
    return COMPACT_COMIC_WARNING_PREFIXES if @book.comicbook?

    COMPACT_NON_COMIC_WARNING_PREFIXES
  end

  def compact_distinct_imprint_revision?(imprint, raw_imprint, num)
    return false if num.start_with?("0") || num.length > 2

    if raw_imprint && raw_imprint.bytesize == imprint.bytesize && raw_imprint.match?(/[A-Z]/) && raw_imprint.match?(/[a-z]/)
      if imprint.end_with?("rev", "ver") && imprint.bytesize > 3
        prev_b = raw_imprint.getbyte(imprint.bytesize - 4)
        mark_b = raw_imprint.getbyte(imprint.bytesize - 3)
        return true if prev_b.between?(97, 122) && mark_b.between?(65, 90)
      end
      if imprint.end_with?("v", "r") && num.length == 1 && imprint.bytesize > 1
        prev_b = raw_imprint.getbyte(imprint.bytesize - 2)
        mark_b = raw_imprint.getbyte(imprint.bytesize - 1)
        return true if prev_b.between?(97, 122) && mark_b.between?(65, 90)
      end
      false
    else
      imprint == "rev" || imprint == "ver" || (imprint.end_with?("rev") && imprint.bytesize >= 6)
    end
  end

  def strip_compact_series_suffixes(stem, suffixes:, raw_stem: nil)
    current = stem
    raw_current = raw_stem
    8.times do
      if raw_current && current.bytesize == raw_current.bytesize && raw_current.match?(COMPACT_UPPERCASE_TWO_LETTER_LANG)
        next_len = current.bytesize - 2
        if next_len.positive?
          before_lang = current.byteslice(0...next_len)
          prev_byte = before_lang.getbyte(next_len - 1)
          if (prev_byte >= 48 && prev_byte <= 57) || before_lang.match?(COMPACT_TAIL_TECH_BEFORE_LANG)
            current = before_lang
            raw_current = raw_current.byteslice(0...next_len)
            next
          else
            _u, after_u = extract_compact_series_unit(before_lang)
            if parse_compact_single_position(after_u, allow_large_roman: _u.present?).present? || compact_sequence_number_suffix?(after_u)
              current = before_lang
              raw_current = raw_current.byteslice(0...next_len)
              next
            end
          end
        end
      end
      rev_stripped = current.sub(COMPACT_SERIES_REVISION_SUFFIX, "")
      if rev_stripped != current && !rev_stripped.empty? && rev_stripped != "no"
        raw_current = raw_current&.byteslice(0...rev_stripped.bytesize)
        current = rev_stripped
        next
      end
      codec_br_stripped = current.sub(COMPACT_SERIES_CODEC_BITRATE_SUFFIX, "")
      if codec_br_stripped != current && !codec_br_stripped.empty?
        raw_current = raw_current&.byteslice(0...codec_br_stripped.bytesize)
        current = codec_br_stripped
        next
      end
      generic_br_stripped = current.sub(COMPACT_SERIES_GENERIC_BITRATE_SUFFIX, "")
      if generic_br_stripped != current && !generic_br_stripped.empty? &&
        !COMPACT_SERIES_VOLUME_UNIT_PREFIXES.include?(generic_br_stripped)
        raw_current = raw_current&.byteslice(0...generic_br_stripped.bytesize)
        current = generic_br_stripped
        next
      end
      br_stripped = current.sub(COMPACT_SERIES_STANDARD_BITRATE_SUFFIX, "")
      if br_stripped != current && !br_stripped.empty?
        raw_current = raw_current&.byteslice(0...br_stripped.bytesize)
        current = br_stripped
        next
      end
      bit_depth_stripped = current.sub(COMPACT_SERIES_BIT_DEPTH_SUFFIX, "")
      if bit_depth_stripped != current && !bit_depth_stripped.empty?
        raw_current = raw_current&.byteslice(0...bit_depth_stripped.bytesize)
        current = bit_depth_stripped
        next
      end
      if current.bytesize > 4 && (yr_m = current.match(COMPACT_DIGITS_END_WITH_PUBLICATION_YEAR))
        before_yr = current.byteslice(0...yr_m.byteoffset(0).first)
        yr_ok = if before_yr.match?(/\A\d+\z/)
          before_yr.sub(/\A0+(?=\d)/, "").length <= 3 && (before_yr.start_with?("0") || before_yr.length <= 2)
        else
          !COMPACT_SERIES_VOLUME_UNIT_PREFIXES.include?(before_yr) && !before_yr.match?(/\d{4}\z/)
        end
        if yr_ok
          raw_current = raw_current&.byteslice(0...before_yr.bytesize)
          current = before_yr
          next
        end
      end
      suffix = suffixes.find do |word|
        current.end_with?(word) && current.bytesize > word.bytesize
      end
      break unless suffix

      yield suffix if block_given?
      next_stem = current.delete_suffix(suffix)
      if next_stem.end_with?("and") && next_stem.bytesize > 3
        before_and = next_stem.delete_suffix("and")
        if suffixes.any? { |word| before_and.end_with?(word) && before_and.bytesize > word.bytesize }
          next_stem = before_and
        end
      end
      raw_current = raw_current&.byteslice(0...next_stem.bytesize)
      current = next_stem
    end
    current
  end

  def compact_benign_tail?(tail, raw_tail:, suffixes:)
    return true if tail.empty?

    padded = "0#{tail}"
    raw_padded = raw_tail ? "0#{raw_tail}" : nil
    strip_compact_series_suffixes(padded, suffixes: suffixes, raw_stem: raw_padded) == "0"
  end

  def record_compact_series_observation(pos_tuple, series_forms)
    @observed_compact_series_positions << pos_tuple if @observed_compact_series_positions
    return false unless @observed_series_positions_by_form

    cache_key = [ series_forms.object_id, pos_tuple ]
    @observed_series_bucket_results ||= {}
    return @observed_series_bucket_results[cache_key] if @observed_series_bucket_results.key?(cache_key)

    conflict = false
    series_forms.each do |form|
      positions = @observed_series_positions_by_form[form]
      positions << pos_tuple
      conflict = true if positions.size > 1
    end
    @observed_series_bucket_results[cache_key] = conflict
  end

  def extract_compact_series_unit(rest, raw_rest: nil)
    unit_prefix = COMPACT_SERIES_VOLUME_UNIT_PREFIXES.find do |unit|
      next false unless rest.start_with?(unit) && rest.bytesize > unit.bytesize
      next false if unit.end_with?("s") && compact_plural_unit_steals_s_word?(
        rest.byteslice((unit.bytesize - 1)..),
        raw_rest ? raw_rest.byteslice((unit.bytesize - 1)..) : nil
      )

      after_unit = rest.delete_prefix(unit)
      if unit == "no" || unit == "t" || unit == "v"
        next false if unit == "v" && raw_rest&.start_with?("V") && after_unit.match?(/\A(?:1[4-9]\d{2}|20\d{2})(?:\z|\D)/)

        after_unit.match?(/\A\d/)
      else
        raw_after = raw_rest ? raw_rest.byteslice(unit.bytesize..) : after_unit
        next false if compact_strong_unit_ordinary_word_excluded?(unit, after_unit, raw_after)

        after_unit.match?(/\A\d/) ||
          parse_compact_single_position(after_unit, allow_large_roman: true).present? ||
          compact_sequence_number_suffix?(after_unit) ||
          extract_leading_alpha_position(
            raw_after,
            allow_large_roman: true,
            allow_single_upper_roman_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit),
            allow_lower_roman: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit),
            allow_single_lower_roman_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit),
            allow_lower_cardinal_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit)
          ).present?
      end
    end
    unit_prefix ? [ unit_prefix, rest.delete_prefix(unit_prefix) ] : [ nil, rest ]
  end

  def compact_leading_lettered_subdivision?(raw_tail)
    return false if raw_tail.nil? || raw_tail.empty?
    return false if raw_tail.match?(/\Acdrip/i)
    return true if raw_tail.match?(COMPACT_LEADING_LETTERED_LIST_PATTERN)

    COMPACT_LEADING_LETTERED_UNIT_PATTERNS.any? { |pat| raw_tail.match?(pat) }
  end

  def compact_leading_subdivision?(tail, raw_tail)
    return false if tail.nil? || tail.empty?
    return true if matches_compact_sequence_prefix?(tail, raw_candidate: raw_tail)
    return true if compact_leading_lettered_subdivision?(raw_tail)

    COMPACT_REPEATED_UNIT_PREFIXES.any? do |unit|
      next false unless tail.start_with?(unit) && tail.bytesize > unit.bytesize

      raw_after = (raw_tail || tail).byteslice(unit.bytesize..)
      extract_leading_alpha_position(raw_after, check_range: false, allow_large_roman: true).present?
    end
  end

  def compact_direct_tech_tail?(tail, raw_tail = nil, digits: nil)
    return false if tail.nil? || tail.empty?
    if digits
      return false if tail.match?(/\Akhz/i) && !COMPACT_STANDARD_KHZ_RATES.include?(digits)
      return false if tail.match?(/\Ahz/i) && !COMPACT_STANDARD_SAMPLE_RATES.include?(digits)
      return false if tail.match?(/\Abits?/i) && !COMPACT_STANDARD_BIT_DEPTHS.include?(digits)
    end
    return true if tail.match?(COMPACT_DIRECT_TECH_UNIT_PREFIX)
    return true if digits && tail == "k" && COMPACT_SUPPORTED_SHORT_BITRATES.include?(digits)

    if (m = tail.match(COMPACT_LEADING_TECH_UNIT))
      after_down = tail.byteslice(m[0].bytesize..)
      return true if after_down.empty?

      after_raw = raw_tail ? raw_tail.byteslice(m[0].bytesize..) : nil
      if !compact_tail_has_continuation_conflict?(after_down, after_raw, allow_lowercase_lang_year: true) &&
        (compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
         compact_all_metadata_tail?(after_down, after_raw))
        return true
      end
    end
    if digits && COMPACT_SUPPORTED_SHORT_BITRATES.include?(digits) && tail.start_with?("k") && tail.bytesize > 1
      after_down = tail.byteslice(1..)
      after_raw = raw_tail ? raw_tail.byteslice(1..) : nil
      if !compact_tail_has_continuation_conflict?(after_down, after_raw, allow_lowercase_lang_year: true) &&
        (compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
         compact_all_metadata_tail?(after_down, after_raw))
        return true
      end
    end
    false
  end

  def compact_leading_tech_tail?(tail, raw_tail)
    return false if tail.nil? || tail.empty?
    return false unless (dm = tail.match(/\A(\d+)(.*)\z/))

    digits = dm[1]
    rest_down = dm[2]
    rest_raw = raw_tail&.byteslice(digits.bytesize..)
    compact_direct_tech_tail?(rest_down, rest_raw, digits: digits)
  end

  def compact_leading_year_tail?(raw_tail)
    return false if raw_tail.nil? || raw_tail.bytesize < 4
    return false unless (m = raw_tail.match(COMPACT_LEADING_PUBLICATION_YEAR))

    after_year_raw = raw_tail.byteslice(m[0].bytesize..)
    return true if after_year_raw.empty?
    return false if after_year_raw.getbyte(0) >= 48 && after_year_raw.getbyte(0) <= 57

    after_year_down = after_year_raw.downcase
    after_year_raw.match?(/\A[A-Z][a-z]/) ||
      compact_benign_tail?(after_year_down, raw_tail: after_year_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
      compact_all_metadata_tail?(after_year_down, after_year_raw) ||
      compact_tail_has_continuation_conflict?(after_year_down, after_year_raw)
  end

  def compact_bitrate_unit_tail?(tail, raw_tail)
    return false if tail.nil? || tail.empty?
    return true if tail.match?(/\A(?:kbps|kbit|khz|hz|bits?|k(?![a-z]))/i)

    if tail.start_with?("k") && tail.bytesize > 1
      after_down = tail.byteslice(1..)
      after_raw = raw_tail ? raw_tail.byteslice(1..) : nil
      return true if compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
      return true if compact_all_metadata_tail?(after_down, after_raw)
      return true if compact_tail_has_continuation_conflict?(after_down, after_raw)
    end
    false
  end

  def compact_split_trailing_rate_offset(digits, tail, raw_tail)
    return nil unless compact_bitrate_unit_tail?(tail, raw_tail)

    pattern = if tail.match?(/\Ahz/i)
      COMPACT_DIGITS_END_WITH_SAMPLE_RATE
    elsif tail.match?(/\Akhz/i)
      COMPACT_DIGITS_END_WITH_KHZ_RATE
    elsif tail.match?(/\Abits?/i)
      COMPACT_DIGITS_END_WITH_BIT_DEPTH
    else
      COMPACT_DIGITS_END_WITH_STANDARD_BITRATE
    end
    br_m = digits.match(pattern)
    br_m&.byteoffset(0)&.first
  end

  def compact_leading_metadata_steps(cur_down, cur_raw, include_terminal: false, single_letter_start: false)
    steps = []
    len = cur_down.bytesize
    if (bm = cur_down.match(COMPACT_LEADING_BITRATE_METADATA)) && (bm[0].bytesize < len || include_terminal)
      steps << bm[0].bytesize
    end
    if (sm = cur_down.match(COMPACT_LEADING_SHORT_BITRATE)) && (sm[0].bytesize < len || include_terminal)
      steps << sm[0].bytesize
    end
    if cur_raw && len >= 4 && (ym = cur_raw.match(COMPACT_LEADING_PUBLICATION_YEAR))
      if len == 4
        steps << 4 if include_terminal
      else
        next_byte = cur_raw.getbyte(4)
        after_yr_down = cur_down.byteslice(4..)
        is_rate = after_yr_down.match?(COMPACT_LEADING_TECH_UNIT) ||
          (after_yr_down.start_with?("k") && COMPACT_SUPPORTED_SHORT_BITRATES.include?(ym[0]))
        next_is_rate = after_yr_down.match?(COMPACT_LEADING_BITRATE_METADATA) ||
          after_yr_down.match?(COMPACT_LEADING_SHORT_BITRATE)
        steps << 4 if !is_rate && ((next_byte < 48 || next_byte > 57) || next_is_rate)
      end
    end
    if (rm = cur_down.match(/\A(?:ver|rev|v|r)(\d+)/))
      full_len = rm[0].bytesize
      steps << full_len if full_len < len || include_terminal
      prefix_len = full_len - rm[1].bytesize
      if rm[1].bytesize >= 3
        [ 1, 2 ].each do |rev_digits|
          split_len = prefix_len + rev_digits
          next unless split_len < len

          rem_after_rev = cur_down.byteslice(split_len..)
          if rem_after_rev.match?(COMPACT_LEADING_BITRATE_METADATA) ||
            rem_after_rev.match?(COMPACT_LEADING_SHORT_BITRATE) ||
            rem_after_rev.match?(COMPACT_LEADING_PUBLICATION_YEAR)
            steps << split_len
          end
        end
      end
    end
    if (len > 2 || (include_terminal && len == 2)) && cur_down.match?(COMPACT_TWO_LETTER_LANG_PREFIX)
      lang_ok = if single_letter_start
        rem_raw = cur_raw&.byteslice(2..)
        if len == 2
          cur_raw && cur_raw == cur_raw.upcase
        else
          (cur_raw && cur_raw.byteslice(0, 2) == cur_raw.byteslice(0, 2).upcase) ||
            rem_raw&.match?(/\A[A-Z0-9]/) ||
            (len - 2) >= 4
        end
      else
        true
      end
      steps << 2 if lang_ok
    end
    COMPACT_BROAD_SERIES_AFFIXES.each do |w|
      next unless cur_down.start_with?(w) && (len > w.bytesize || (include_terminal && len == w.bytesize))
      next if single_letter_start && w.bytesize <= 2 && !(cur_raw && cur_raw.byteslice(0, w.bytesize) == w.upcase)

      steps << w.bytesize
    end
    steps.uniq!
    steps
  end

  def compact_all_metadata_tail?(tail, raw_tail, single_letter_roman: false)
    return false if tail.nil? || tail.empty?

    len = tail.bytesize
    reachable = Array.new(len + 1, false)
    reachable[0] = true
    pos = 0
    while pos < len
      if reachable[pos]
        sub_down = tail.byteslice(pos..)
        sub_raw = raw_tail&.byteslice(pos..)
        compact_leading_metadata_steps(
          sub_down,
          sub_raw,
          include_terminal: true,
          single_letter_start: single_letter_roman && pos == 0
        ).each do |step|
          next_pos = pos + step
          return true if next_pos == len

          reachable[next_pos] = true if next_pos < len
        end
      end
      pos += 1
    end
    false
  end

  def compact_tail_has_continuation_conflict?(tail, raw_tail, check_range: true, allow_lowercase_lang_year: false, allow_single_range_roman: true)
    return false if tail.nil? || tail.empty?

    len = tail.bytesize
    reachable = Array.new(len + 1, 0)
    reachable[0] = allow_lowercase_lang_year ? 2 : 1
    pos = 0
    while pos < len
      state = reachable[pos]
      if state.positive?
        sub_down = tail.byteslice(pos..)
        sub_raw = raw_tail&.byteslice(pos..)
        lang_year_ok = (state & 2) != 0
        return true if check_range && compact_leading_range_continuation?(
          sub_down, sub_raw,
          allow_lowercase_lang_year: lang_year_ok,
          allow_single_range_roman: allow_single_range_roman
        )
        return true if compact_leading_subdivision?(sub_down, sub_raw)
        return true if compact_collection_label_token?(sub_raw || sub_down)

        rate_len = if (bm = sub_down.match(COMPACT_LEADING_BITRATE_METADATA)) && bm[0].bytesize < sub_down.bytesize
          bm[0].bytesize
        elsif (sm = sub_down.match(COMPACT_LEADING_SHORT_BITRATE)) && sm[0].bytesize < sub_down.bytesize
          sm[0].bytesize
        end
        compact_leading_metadata_steps(sub_down, sub_raw).each do |step|
          next_pos = pos + step
          next unless next_pos < len

          next_state = (lang_year_ok || step == rate_len) ? 2 : 1
          reachable[next_pos] |= next_state
        end
      end
      pos += 1
    end
    false
  end

  def compact_leading_range_continuation?(tail, raw_tail, allow_alpha: true, allow_lowercase_lang_year: false, allow_single_range_roman: true, allow_named_list: true)
    effective_raw = raw_tail || tail
    if (m = tail.match(COMPACT_LEADING_DIGIT_RANGE_CONTINUATION))
      after_num = tail.byteslice(m[0].bytesize..)
      raw_after_num = effective_raw.byteslice(m[0].bytesize..)
      matched_digits = m[:digits]
      year_pattern = allow_lowercase_lang_year ? /\A(?:en|de)(?:1[4-9]\d{2}|20\d{2})(?!\d)/i : /\A(?:EN|DE)(?:1[4-9]\d{2}|20\d{2})(?!\d)/
      lang_year = effective_raw.match?(year_pattern) &&
        !after_num.match?(COMPACT_LEADING_TECH_UNIT) &&
        !(after_num.start_with?("k") && COMPACT_SUPPORTED_SHORT_BITRATES.include?(matched_digits))
      unless effective_raw.match?(/\A(?:EN|DE)(?i:(?:ver|rev|v)\d)/) || lang_year
        is_lang_rate = tail.match?(/\A(?:en|de)\d/) && !matched_digits.start_with?("0")
        return true unless is_lang_rate && compact_direct_tech_tail?(after_num, raw_after_num, digits: matched_digits)
      end
    end
    return false unless allow_alpha

    COMPACT_RANGE_OR_PARTIAL_CONNECTORS.each do |conn|
      next unless tail.start_with?(conn) && tail.bytesize > conn.bytesize

      orig_rest_down = tail.delete_prefix(conn)
      orig_rest_raw = effective_raw.byteslice(conn.bytesize..)
      if conn == "with" && orig_rest_down.start_with?("illustrations")
        after_illus_down = orig_rest_down.byteslice(13..)
        after_illus_raw = orig_rest_raw.byteslice(13..)
        next if after_illus_down.empty? ||
          compact_benign_tail?(after_illus_down, raw_tail: after_illus_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
          compact_all_metadata_tail?(after_illus_down, after_illus_raw)
      end
      rest_down = orig_rest_down
      rest_raw = orig_rest_raw
      unit = COMPACT_SERIES_VOLUME_UNIT_PREFIXES.find do |u|
        next false if u == "no" || u == "t" || u == "v"

        rest_down.start_with?(u) && rest_down.bytesize > u.bytesize
      end
      if unit
        rest_down = rest_down.delete_prefix(unit)
        rest_raw = rest_raw.byteslice(unit.bytesize..)
      end
      unambiguous_conn = !COMPACT_AMBIGUOUS_RANGE_CONNECTORS.include?(conn)
      return true if extract_leading_alpha_position(
        rest_raw,
        check_range: false,
        allow_large_roman: unit.present?,
        allow_single_upper_roman_tail: (allow_single_range_roman && unambiguous_conn) || (unit.present? && COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit)),
        allow_bare_upper_roman_tail: unambiguous_conn,
        allow_lower_roman: unit.present? && COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit),
        allow_lower_cardinal_tail: (allow_single_range_roman && unambiguous_conn) || (unit.present? && COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit))
      ).present?
      if ((allow_single_range_roman && unambiguous_conn) || unit.present?) &&
        compact_leading_cased_roman_endpoint?(
          rest_down, rest_raw,
          allow_large_roman: unit.present?,
          allow_single_roman: (allow_single_range_roman && unambiguous_conn) || (unit.present? && COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(unit))
        )
        return true
      end
      if allow_single_range_roman && allow_named_list && COMPACT_NAMED_LIST_CONNECTORS.include?(conn)
        next if COMPACT_CONNECTOR_WHOLE_WORDS.include?(tail.sub(/\d+\z/, "")) || tail.start_with?("android")

        boundary_ok = orig_rest_raw.match?(/\A[A-Z][A-Za-z]/) || orig_rest_raw.match?(/\A[a-z]{3,}/)
        if boundary_ok &&
          !compact_benign_tail?(orig_rest_down, raw_tail: orig_rest_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) &&
          !compact_all_metadata_tail?(orig_rest_down, orig_rest_raw)
          return true
        end
      end
    end
    false
  end

  def compact_leading_cased_roman_endpoint?(rest_down, rest_raw, allow_large_roman:, allow_single_roman: false)
    return false unless (m = rest_raw.match(/\A([IVXLCDMivxlcdm]+)(.*)\z/))

    roman = m[1]
    raw_tail = m[2]
    if !raw_tail.empty? && raw_tail.getbyte(0).between?(97, 122) && roman.getbyte(roman.bytesize - 1).between?(65, 90)
      raw_tail = "#{roman[-1]}#{raw_tail}"
      roman = roman[0...-1]
    end
    return false if roman.empty?

    max_prefix = roman.bytesize < 15 ? roman.bytesize : 15
    max_prefix.downto(1) do |k|
      prefix = roman.byteslice(0...k)
      pos = parse_compact_single_position(prefix.downcase, allow_large_roman: allow_large_roman)
      next unless pos

      tail_raw = "#{roman.byteslice(k..)}#{raw_tail}"
      return true if tail_raw.empty?
      next if tail_raw.bytesize == 1
      next if compact_viable_affix_prefix?(rest_down, rest_raw, min_bytesize: prefix.bytesize)

      tail_down = tail_raw.downcase
      return true if tail_raw.match?(/\A[A-Z]/) ||
        compact_leading_year_tail?(tail_raw) ||
        compact_leading_tech_tail?(tail_down, tail_raw) ||
        compact_all_metadata_tail?(tail_down, tail_raw, single_letter_roman: prefix.bytesize == 1) ||
        compact_benign_tail?(tail_down, raw_tail: tail_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        (tail_raw.match?(/\A[a-z]{2,}/) &&
          (allow_large_roman || pos.first <= 49) &&
          (allow_single_roman || COMPACT_UNAMBIGUOUS_UPPER_ROMAN.include?(prefix.upcase)) &&
          !COMPACT_UPPER_ROMAN_WORD_EXCLUSIONS.include?(rest_down.sub(/\d+\z/, "")) &&
          !rest_down.match?(/\A(?:ver|version)\d/))
    end
    false
  end

  def extract_leading_alpha_position(raw_str, check_range: true, allow_large_roman: false, allow_upper_roman_tail: false, allow_single_upper_roman_tail: false, allow_bare_upper_roman_tail: true, allow_bare_vx_roman_tail: false, allow_lower_roman: false, allow_single_lower_roman_tail: false, allow_lower_cardinal_tail: false)
    return nil if raw_str.nil? || raw_str.empty?

    down = raw_str.downcase
    COMPACT_CARDINAL_WORDS_DESC.each do |word|
      next unless down.start_with?(word)

      raw_tail = raw_str.byteslice(word.bytesize..)
      tail = raw_tail.downcase
      next_byte = raw_tail.getbyte(0)
      prev_byte = raw_str.getbyte(word.bytesize - 1)
      camel_split = !raw_tail.empty? && prev_byte >= 97 && prev_byte <= 122 && next_byte >= 65 && next_byte <= 90
      ordinal_affix = !camel_split && COMPACT_BENIGN_EDITION_AFFIXES.any? do |affix|
        next false unless affix.bytesize > word.bytesize && affix.start_with?(word) && down.start_with?(affix)

        after_affix = down.byteslice(affix.bytesize..)
        after_affix_raw = raw_str.byteslice(affix.bytesize..)
        after_affix.empty? ||
          after_affix.match?(/\A\d/) ||
          COMPACT_BENIGN_SERIES_AFFIXES.any? { |w2| after_affix.start_with?(w2) } ||
          compact_leading_two_letter_lang_valid?(after_affix, after_affix_raw, prefixes: COMPACT_BENIGN_SERIES_AFFIXES) ||
          (after_affix.start_with?("ed") && after_affix.bytesize > 2 &&
            (after_affix_raw.byteslice(2..).match?(/\A\d/) ||
              extract_compact_series_unit(after_affix.byteslice(2..), raw_rest: after_affix_raw.byteslice(2..)).first.present?)) ||
          extract_compact_series_unit(after_affix, raw_rest: after_affix_raw).first.present? ||
          parse_compact_single_position(after_affix, allow_large_roman: false).present?
      end
      next if ordinal_affix

      delimited = raw_tail.empty? ||
        (next_byte >= 48 && next_byte <= 57) ||
        (next_byte >= 65 && next_byte <= 90) ||
        compact_tail_has_continuation_conflict?(tail, raw_tail, check_range: check_range) ||
        compact_all_metadata_tail?(tail, raw_tail) ||
        compact_benign_tail?(tail, raw_tail: raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        (allow_lower_cardinal_tail &&
          raw_tail.match?(/\A[a-z]{2,}/) &&
          !COMPACT_CARDINAL_WORD_CONTINUATIONS.include?(down.sub(/\d+\z/, "")))
      return [ [ COMPACT_CARDINAL_TO_INT[word] ], tail, raw_tail ] if delimited
    end

    if (rm = raw_str.match(/\A([IVXLCDM]+)(.*)\z/)) && !compact_upper_roman_word_excluded?(down, raw_str)
      roman = rm[1]
      raw_tail = rm[2]
      kept_full_before_lower = false
      if !raw_tail.empty? && raw_tail.getbyte(0) >= 97 && raw_tail.getbyte(0) <= 122
        tail_down = raw_tail.downcase
        popped_raw = "#{roman[-1]}#{raw_tail}"
        popped_down = popped_raw.downcase
        popped_is_metadata = compact_all_metadata_tail?(popped_down, popped_raw, single_letter_roman: roman.bytesize == 2) ||
          compact_benign_tail?(popped_down, raw_tail: popped_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
          compact_tail_has_continuation_conflict?(popped_down, popped_raw, check_range: check_range) ||
          compact_requested_title_tail?(popped_down, popped_raw)
        full_roman_pos = if roman.bytesize >= 2 && !popped_is_metadata &&
          !compact_upper_roman_word_excluded?(down, raw_str) &&
          !compact_viable_affix_prefix?(down, raw_str, min_bytesize: roman.bytesize)
          parse_compact_single_position(roman.downcase, allow_large_roman: allow_large_roman)
        end
        single_upper_before_lower = roman.bytesize == 1 &&
          raw_tail.match?(/\A[a-z]{2,}/) &&
          !compact_upper_roman_word_excluded?(down, raw_str) &&
          !compact_viable_affix_prefix?(down, raw_str, min_bytesize: 1) &&
          !down.match?(/\A(?:ver|version)\d/) &&
          (
            (allow_single_upper_roman_tail && (
              %w[V X].include?(roman) ||
              (roman == "I" && raw_tail.bytesize >= 4 && !compact_single_i_ordinary_word?(down, raw_str))
            )) ||
            (allow_bare_vx_roman_tail && (
              roman == "X" ||
              (roman == "V" && raw_tail.match?(/\A[bcdfghjklmnpqrstvwxz][a-z]/) && !down.start_with?("vf", "vbr", "vlad", "vlog")) ||
              (roman == "I" && raw_tail.bytesize >= 4 && !compact_single_i_ordinary_word?(down, raw_str))
            ))
          )
        keep_full = raw_tail.match?(/\A(?:ver|rev|v)\d/i) ||
          compact_all_metadata_tail?(tail_down, raw_tail, single_letter_roman: roman.bytesize == 1) ||
          compact_benign_tail?(tail_down, raw_tail: raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
          compact_tail_has_continuation_conflict?(tail_down, raw_tail, check_range: check_range) ||
          compact_requested_title_tail?(tail_down, raw_tail) ||
          full_roman_pos.present? ||
          single_upper_before_lower
        if keep_full
          kept_full_before_lower = full_roman_pos.present? || single_upper_before_lower
        else
          raw_tail = popped_raw
          roman = roman[0...-1]
        end
      end

      unless roman.empty?
        upper_fallback = nil
        saw_valid_longer_roman = false
        max_prefix = roman.bytesize < 15 ? roman.bytesize : 15
        max_prefix.downto(1) do |k|
          prefix = roman.byteslice(0...k)
          pos = parse_compact_single_position(prefix.downcase, allow_large_roman: allow_large_roman)
          next unless pos

          split_raw_tail = "#{roman.byteslice(k..)}#{raw_tail}"
          split_tail = split_raw_tail.downcase
          if split_raw_tail.empty?
            return [ pos, split_tail, split_raw_tail ]
          end

          next if split_raw_tail.bytesize == 1
          next if split_raw_tail.match?(/\A\d+\z/) && !split_raw_tail.match?(PUBLICATION_YEAR_TOKEN)
          next if compact_viable_affix_prefix?(down, raw_str, min_bytesize: prefix.bytesize)

          regular_delimited = split_raw_tail.match?(/\A(?:(?i:\d+(?:st|nd|rd|th|kbps|khz|kbit|bit))|[A-Z][a-z]|(?i:(?:ver|rev|v)\d))/) ||
            compact_leading_year_tail?(split_raw_tail) ||
            compact_leading_tech_tail?(split_tail, split_raw_tail) ||
            compact_all_metadata_tail?(split_tail, split_raw_tail, single_letter_roman: prefix.bytesize == 1) ||
            compact_tail_has_continuation_conflict?(split_tail, split_raw_tail, check_range: check_range) ||
            compact_benign_tail?(split_tail, raw_tail: split_raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
            compact_requested_title_tail?(split_tail, split_raw_tail) ||
            (kept_full_before_lower && k == roman.bytesize && split_raw_tail.match?(/\A[a-z]{2,}/))
          return [ pos, split_tail, split_raw_tail ] if regular_delimited

          if upper_fallback.nil? && !saw_valid_longer_roman && split_raw_tail.match?(/\A[A-Z]{2,}/)
            blocked_upper_word = compact_upper_roman_word_excluded?(down, raw_str) ||
              down.match?(/\A(?:ver|version)\d/)
            upper_roman_delimited = if blocked_upper_word
              false
            elsif allow_single_upper_roman_tail
              allow_large_roman || pos.first <= 49
            elsif allow_bare_vx_roman_tail && (
              prefix == "X" ||
              (prefix == "V" && split_raw_tail.bytesize >= 4 && !compact_single_v_ordinary_word?(down, raw_str)) ||
              (prefix == "I" && split_raw_tail.bytesize >= 4 && !compact_single_i_ordinary_word?(down, raw_str))
            )
              true
            elsif allow_large_roman || allow_upper_roman_tail
              prefix.bytesize >= 2 && (allow_large_roman || pos.first <= 49)
            elsif allow_bare_upper_roman_tail
              COMPACT_UNAMBIGUOUS_UPPER_ROMAN.include?(prefix)
            else
              COMPACT_STRICT_UPPER_ROMAN.include?(prefix)
            end
            upper_fallback = [ pos, split_tail, split_raw_tail ] if upper_roman_delimited
          end
          saw_valid_longer_roman = true if prefix.bytesize >= 2 && !compact_upper_roman_word_excluded?(down, raw_str)
        end
        return upper_fallback if upper_fallback
      end
    end

    title_case_roman = raw_str.match?(/\A[IVXLCDM][ivxlcdm]/)
    if ((allow_lower_roman && raw_str.match?(/\A(?:[ivxlcdm]|[IVXLCDM][ivxlcdm])/)) || title_case_roman || raw_str.getbyte(0).between?(97, 122)) &&
      (lrm = raw_str.match(/\A([IVXLCDMivxlcdm]+)(.*)\z/))
      roman = lrm[1]
      raw_tail = lrm[2]
      if !raw_tail.empty? && raw_tail.getbyte(0).between?(97, 122) && roman.getbyte(roman.bytesize - 1).between?(65, 90)
        raw_tail = "#{roman[-1]}#{raw_tail}"
        roman = roman[0...-1]
      end
      return nil if roman.empty?

      lower_fallback = nil
      saw_valid_longer_lower_roman = false
      max_prefix = roman.bytesize < 15 ? roman.bytesize : 15
      max_prefix.downto(1) do |k|
        next if title_case_roman && k == 1

        prefix = roman.byteslice(0...k)
        pos = parse_compact_single_position(prefix.downcase, allow_large_roman: allow_large_roman)
        next unless pos

        split_raw_tail = "#{roman.byteslice(k..)}#{raw_tail}"
        split_tail = split_raw_tail.downcase
        if split_raw_tail.empty?
          return [ pos, split_tail, split_raw_tail ] if (allow_lower_roman && (allow_single_lower_roman_tail || prefix.bytesize >= 2)) || (title_case_roman && prefix.bytesize >= 2)

          next
        end

        next if split_raw_tail.bytesize == 1
        next if split_raw_tail.match?(/\A\d+\z/) && !split_raw_tail.match?(PUBLICATION_YEAR_TOKEN)
        next if compact_viable_affix_prefix?(down, raw_str, min_bytesize: prefix.bytesize)

        if (!allow_lower_roman && !title_case_roman) || (allow_lower_roman && !allow_single_lower_roman_tail && !title_case_roman && prefix.bytesize == 1)
          next if compact_upper_roman_word_excluded?(down, raw_str)
          next unless prefix.bytesize >= 2 || pos.first <= 20

          if split_raw_tail.match?(/\A[A-Z]/) ||
            compact_tail_has_continuation_conflict?(split_tail, split_raw_tail, check_range: check_range) ||
            compact_requested_title_tail?(split_tail, split_raw_tail) ||
            (split_tail.bytesize >= 4 && (
              compact_all_metadata_tail?(split_tail, split_raw_tail, single_letter_roman: prefix.bytesize == 1) ||
              compact_benign_tail?(split_tail, raw_tail: split_raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
            ))
            return [ pos, split_tail, split_raw_tail ]
          end
          if allow_bare_vx_roman_tail && lower_fallback.nil? && !saw_valid_longer_lower_roman &&
            split_raw_tail.match?(/\A[a-z]{2,}/) && !down.match?(/\A(?:ver|version)\d/) &&
            (
              prefix == "x" ||
              (prefix == "v" && split_raw_tail.match?(/\A[bcdfghjklmnpqrstvwxz][a-z]/) && !down.start_with?("vf", "vbr", "vlad", "vlog")) ||
              (prefix == "i" && split_raw_tail.bytesize >= 4 && !compact_single_i_ordinary_word?(down, raw_str))
            )
            lower_fallback = [ pos, split_tail, split_raw_tail ]
          end
          next
        end

        regular_delimited = split_raw_tail.match?(/\A(?:(?i:\d+(?:st|nd|rd|th|kbps|khz|kbit|bit))|[A-Z]|(?i:(?:ver|rev|v)\d))/) ||
          compact_leading_year_tail?(split_raw_tail) ||
          compact_leading_tech_tail?(split_tail, split_raw_tail) ||
          compact_all_metadata_tail?(split_tail, split_raw_tail, single_letter_roman: prefix.bytesize == 1) ||
          compact_tail_has_continuation_conflict?(split_tail, split_raw_tail, check_range: check_range) ||
          compact_benign_tail?(split_tail, raw_tail: split_raw_tail, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
          compact_requested_title_tail?(split_tail, split_raw_tail)
        return [ pos, split_tail, split_raw_tail ] if regular_delimited

        if allow_lower_roman && lower_fallback.nil? && !saw_valid_longer_lower_roman && split_raw_tail.match?(/\A[a-z]{2,}/)
          blocked_word = compact_upper_roman_word_excluded?(down, raw_str) ||
            down.match?(/\A(?:ver|version)\d/)
          lower_roman_delimited = !blocked_word &&
            (allow_large_roman || pos.first <= 49) &&
            (allow_single_lower_roman_tail || prefix.bytesize >= 2) &&
            (!title_case_roman || COMPACT_STRICT_UPPER_ROMAN.include?(prefix.upcase))
          lower_fallback = [ pos, split_tail, split_raw_tail ] if lower_roman_delimited
        end
        saw_valid_longer_lower_roman = true if prefix.bytesize >= 2 && !compact_upper_roman_word_excluded?(down, raw_str)
      end
      return lower_fallback if lower_fallback
    end

    nil
  end

  def compact_upper_roman_word_excluded?(down, raw_str = nil, allow_trailing_digits: true)
    return false if !allow_trailing_digits && down.match?(/\d\z/)

    base = allow_trailing_digits ? down.sub(/\d+\z/, "") : down
    raw_base = raw_str ? raw_str.byteslice(0...base.bytesize) : nil
    if COMPACT_UPPER_ROMAN_WORD_EXCLUSIONS.include?(base)
      return true if raw_base.nil? ||
        raw_base == base ||
        raw_base == base.upcase ||
        raw_base.match?(/\A[A-Z][a-z]+\z/) ||
        %w[IVory VIdeo].include?(raw_base)
    end

    prefixes = COMPACT_UPPER_ROMAN_COMPOUND_PREFIXES_BY_BYTE[base.getbyte(0)]
    return false unless prefixes

    prefixes.any? do |prefix|
      next false unless base.start_with?(prefix)

      rem_down = base.byteslice(prefix.bytesize..)
      next false if rem_down.empty?

      if raw_base
        raw_prefix = raw_base.byteslice(0...prefix.bytesize)
        next false unless raw_prefix == prefix || raw_prefix == prefix.upcase || raw_prefix.match?(/\A[A-Z][a-z]+\z/)
      end
      rem_raw = raw_base ? raw_base.byteslice(prefix.bytesize..) : rem_down
      COMPACT_PUBLISHER_OR_GROUP_TAILS.include?(rem_down) ||
        compact_benign_tail?(rem_down, raw_tail: rem_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        compact_all_metadata_tail?(rem_down, rem_raw)
    end
  end

  def compact_leading_publisher_prefix_lens(down, raw_str)
    prefixes = COMPACT_UPPER_ROMAN_COMPOUND_PREFIXES_BY_BYTE[down.getbyte(0)]
    return [] unless prefixes

    lens = []
    prefixes.each do |prefix|
      next unless down.start_with?(prefix) && down.bytesize > prefix.bytesize

      if raw_str
        raw_prefix = raw_str.byteslice(0...prefix.bytesize)
        next unless raw_prefix == prefix || raw_prefix == prefix.upcase || raw_prefix.match?(/\A[A-Z][a-z]+\z/)
      end
      after_prefix = down.byteslice(prefix.bytesize..)
      after_raw = raw_str&.byteslice(prefix.bytesize..)
      if after_prefix.match?(/\A\d/) ||
          extract_compact_series_unit(after_prefix, raw_rest: after_raw).first.present? ||
          extract_leading_alpha_position(after_raw || after_prefix, allow_large_roman: false, allow_bare_vx_roman_tail: true, allow_lower_roman: true, allow_lower_cardinal_tail: true).present? ||
          parse_compact_single_position(after_prefix, allow_large_roman: false).present?
        lens << prefix.bytesize
      end
      if (pub_tail = COMPACT_PUBLISHER_OR_GROUP_TAILS_DESC.find { |tail_word| after_prefix.start_with?(tail_word) && after_prefix.bytesize > tail_word.bytesize })
        lens << prefix.bytesize + pub_tail.bytesize
      end
    end
    lens.uniq
  end

  def compact_single_i_ordinary_word?(down, raw_str)
    compact_upper_roman_word_excluded?(down, raw_str) ||
      compact_viable_affix_prefix?(down, raw_str, min_bytesize: 1) ||
      compact_leading_two_letter_lang_valid?(down, raw_str, prefixes: COMPACT_BROAD_SERIES_AFFIXES) ||
      COMPACT_SINGLE_I_PREFIX_EXCLUSIONS.any? { |w| down == w || (down.start_with?(w) && compact_benign_tail?(down.byteslice(w.bytesize..), raw_tail: raw_str&.byteslice(w.bytesize..), suffixes: COMPACT_BROAD_SERIES_AFFIXES)) }
  end

  def compact_allowed_series_tail?(tail, raw_tail, suffixes:)
    return true if tail.empty?
    return true if compact_benign_tail?(tail, raw_tail: raw_tail, suffixes: suffixes)
    return true if compact_requested_title_tail?(tail, raw_tail, suffixes: suffixes)
    return false if suffixes.equal?(COMPACT_BENIGN_SERIES_AFFIXES) && COMPACT_BROAD_ONLY_AFFIXES.any? { |w| tail.gsub("unabridged", "").include?(w) }
    return true if compact_all_metadata_tail?(tail, raw_tail)
    return true if !compact_embedded_partial_or_range_token?(raw_tail || tail) && compact_upper_roman_word_excluded?(tail, raw_tail, allow_trailing_digits: false)
    return true if tail == "android" || tail == "without"

    if (m = tail.match(/\A(?:with|and)(.+)\z/))
      rem_down = m[1]
      rem_raw = raw_tail ? raw_tail.byteslice((tail.bytesize - rem_down.bytesize)..) : rem_down
      return true if compact_benign_tail?(rem_down, raw_tail: rem_raw, suffixes: suffixes) ||
        compact_all_metadata_tail?(rem_down, rem_raw)
    end
    if (m = tail.match(/\A([a-z]+)(?:and|with)([a-z0-9]+)\z/))
      left_down = m[1]
      right_down = m[2]
      right_raw = raw_tail ? raw_tail.byteslice((tail.bytesize - right_down.bytesize)..) : right_down
      left_raw = raw_tail ? raw_tail.byteslice(0...left_down.bytesize) : left_down
      if compact_benign_tail?(left_down, raw_tail: left_raw, suffixes: suffixes) &&
        (compact_benign_tail?(right_down, raw_tail: right_raw, suffixes: suffixes) ||
          compact_all_metadata_tail?(right_down, right_raw))
        return true
      end
    end
    false
  end

  def compact_requested_title_forms
    @compact_requested_title_forms ||= begin
      variants = [ @book.title.to_s ] + SearchTitleVariantService.call(@book.title.to_s)
      forms = variants.flat_map do |text|
        folded = TitleKey.fold(text)
        compact = folded.gsub(/[^a-z0-9]/, "")
        stripped = folded.sub(/\A(?:the|a|an)\s+/i, "").gsub(/[^a-z0-9]/, "")
        [ compact, stripped ]
      end
      forms.uniq.select { |f| f.bytesize >= 4 }.sort_by { |f| -f.bytesize }
    end
  end

  def compact_requested_title_tail?(tail, raw_tail = nil, suffixes: COMPACT_BROAD_SERIES_AFFIXES)
    return false if tail.nil? || tail.empty?

    compact_requested_title_forms.any? do |form|
      next false unless tail.start_with?(form)

      rem_down = tail.byteslice(form.bytesize..)
      next true if rem_down.empty?

      rem_raw = raw_tail ? raw_tail.byteslice(form.bytesize..) : rem_down
      next false if suffixes.equal?(COMPACT_BENIGN_SERIES_AFFIXES) && COMPACT_BROAD_ONLY_AFFIXES.any? { |w| rem_down.gsub("unabridged", "").include?(w) }

      compact_benign_tail?(rem_down, raw_tail: rem_raw, suffixes: suffixes) ||
        compact_all_metadata_tail?(rem_down, rem_raw)
    end
  end

  def compact_ambiguous_roman_split_conflict?(raw_after_unit, alpha_tail_raw, expected)
    return false if alpha_tail_raw.nil? || alpha_tail_raw.bytesize < 3
    return false unless alpha_tail_raw.match?(/\A(?:[a-z]|[A-Z]{2,})/)

    consumed_len = raw_after_unit.bytesize - alpha_tail_raw.bytesize
    return false unless consumed_len >= 2

    consumed = raw_after_unit.byteslice(0...consumed_len)
    return false unless consumed.match?(/\A[IVXLCDMivxlcdm]+\z/)

    shorter = consumed.byteslice(0...(consumed_len - 1)).downcase
    alt_pos = parse_compact_single_position(shorter, allow_large_roman: false)
    return false if alt_pos.nil?

    expected.present? ? (alt_pos != expected) : !(alt_pos == [ 0 ] || alt_pos == [ 1 ])
  end

  def compact_viable_affix_prefix?(down, raw_str, min_bytesize:)
    COMPACT_BROAD_SERIES_AFFIXES.any? do |word|
      next false unless word.bytesize > min_bytesize && down.start_with?(word)

      after_down = down.byteslice(word.bytesize..)
      after_raw = raw_str.byteslice(word.bytesize..)
      after_down.empty? ||
        after_down.match?(/\A\d/) ||
        parse_compact_single_position(after_down, allow_large_roman: false).present? ||
        extract_compact_series_unit(after_down, raw_rest: after_raw).first.present? ||
        extract_leading_alpha_position(after_raw, allow_large_roman: false).present? ||
        compact_benign_tail?(after_down, raw_tail: after_raw, suffixes: COMPACT_BROAD_SERIES_AFFIXES) ||
        compact_all_metadata_tail?(after_down, after_raw)
    end
  end

  def compact_corroborated_series_index
    @compact_corroborated_series_index ||= begin
      by_key = {}
      compact_corroborated_series_entries.each do |series_key, series_forms|
        by_key[series_key] = by_key.key?(series_key) ? (by_key[series_key] | series_forms) : series_forms
      end
      lengths = by_key.keys.map(&:bytesize).uniq.sort.freeze
      [ by_key.freeze, lengths ]
    end
  end

  def each_matching_compact_series_prefix(candidate)
    by_key, lengths = compact_corroborated_series_index
    cand_len = candidate.bytesize
    lengths.each do |key_len|
      break if key_len >= cand_len

      key = candidate.byteslice(0, key_len)
      forms = by_key[key]
      yield key, forms if forms
    end
  end

  def compact_series_prefix_match?(candidate)
    by_key, lengths = compact_corroborated_series_index
    cand_len = candidate.bytesize
    lengths.each do |key_len|
      break if key_len >= cand_len

      return true if by_key.key?(candidate.byteslice(0, key_len))
    end
    false
  end

  def classify_compact_series_group(group_name)
    series_entries = compact_corroborated_series_entries
    return nil if series_entries.empty?

    raw_group = group_name.to_s
    return nil unless raw_group.match?(/\A[A-Za-z0-9]+\z/)

    down = raw_group.downcase
    expected = recorded_series_position_tuple
    matched = false
    matched_non_benign = false
    [
      [ COMPACT_BENIGN_SERIES_AFFIXES, true ],
      [ COMPACT_BROAD_SERIES_AFFIXES, false ]
    ].each do |affixes, allow_match|
      prefix_variants = compact_series_prefix_variants(down, raw_group, prefixes: affixes, series_entries: series_entries)

      prefix_variants.each do |candidate, raw_candidate, bad_prefix_format|
        each_matching_compact_series_prefix(candidate) do |series_key, series_forms|
          raw_rest = candidate.byteslice(series_key.bytesize..)
          raw_rest_orig = raw_candidate.byteslice(series_key.bytesize..)
          next if raw_rest.empty?
          return :conflict if bad_prefix_format || compact_conflicting_medium_token?(raw_rest)

          status = classify_compact_series_rest(
            raw_rest, raw_rest_orig,
            expected: expected, series_forms: series_forms, affixes: affixes, allow_match: allow_match
          )
          return :conflict if status == :conflict
          matched = true if status == :match
          matched_non_benign = true if status == :matched_non_benign
        end
      end
    end
    return :match if matched
    matched_non_benign ? :matched_non_benign : nil
  end

  def compact_leading_sequence_digits?(rest, raw_rest = nil)
    match = rest.match(/\A(\d+)(.*)\z/)
    return false unless match

    digits = match[1]
    tail = match[2]
    raw_tail = raw_rest ? raw_rest.byteslice(digits.bytesize..) : tail
    return false if digits.length == 4 && digits.match?(PUBLICATION_YEAR_TOKEN) && !compact_bitrate_unit_tail?(tail, raw_tail)

    if (br_offset = compact_split_trailing_rate_offset(digits, tail, raw_tail))
      before_br = digits.byteslice(0...br_offset)
      before_br_ok = before_br.present? && (
        before_br.sub(/\A0+(?=\d)/, "").length <= 3 ||
        (before_br.length >= 5 && before_br.match?(COMPACT_DIGITS_END_WITH_PUBLICATION_YEAR) &&
          before_br.byteslice(0...(before_br.bytesize - 4)).sub(/\A0+(?=\d)/, "").length <= 3)
      )
      if before_br_ok
        digits = before_br
        tail = rest.byteslice(before_br.bytesize..)
        raw_tail = (raw_rest || rest).byteslice(before_br.bytesize..)
      end
    end
    if digits.length >= 5 && !compact_bitrate_unit_tail?(tail, raw_tail) &&
      (yr_m = digits.match(COMPACT_DIGITS_END_WITH_PUBLICATION_YEAR))
      before_yr = digits.byteslice(0...yr_m.byteoffset(0).first)
      if before_yr.present? && before_yr.sub(/\A0+(?=\d)/, "").length <= 3 &&
        (before_yr.start_with?("0") || before_yr.length <= 2)
        digits = before_yr
        tail = rest.byteslice(before_yr.bytesize..)
        raw_tail = (raw_rest || rest).byteslice(before_yr.bytesize..)
      end
    end

    if compact_bitrate_unit_tail?(tail, raw_tail)
      return !compact_recognized_rate_for_unit?(digits, tail, raw_tail)
    end

    significant = digits.sub(/\A0+(?=\d)/, "")
    return false unless significant.length <= 3
    return false if !digits.start_with?("0") && compact_direct_tech_tail?(tail, raw_tail, digits: digits)

    true
  end

  def compact_abbrev_sequence_token?(candidate)
    return true if candidate.match?(COMPACT_ABBREV_LETTERED_UNIT)

    scanner = StringScanner.new(candidate)
    if scanner.scan(COMPACT_ABBREV_SE_HEAD)
      se_count = 0
      se_count += 1 while scanner.scan(COMPACT_ABBREV_SE_PART)
      return true if se_count.positive? && scanner.eos?
    end

    scanner.pos = 0
    return false unless scanner.scan(COMPACT_ABBREV_SEQ_HEAD)

    nil while scanner.scan(COMPACT_ABBREV_SEQ_STEP)
    scanner.eos?
  end

  def collection_range_match_length(str, exact: false)
    return nil if str.nil? || str.empty? || str.bytesize > 256

    len = str.bytesize
    after_atom = Array.new(len + 1, 0)
    after_conn = Array.new(len + 1, false)
    after_unit = Array.new(len + 1, false)

    scan_collection_number_atoms(str, 0) { |next_pos| after_atom[next_pos] |= 1 }
    pos = 1
    while pos < len
      if after_atom[pos].positive?
        rest = str.byteslice(pos..)
        COLLECTION_LIST_CONNECTORS.each do |conn|
          after_conn[pos + conn.bytesize] = true if rest.start_with?(conn)
        end
      end
      if after_conn[pos]
        rest = str.byteslice(pos..)
        scan_collection_number_atoms(str, pos) { |next_pos| after_atom[next_pos] |= 2 }
        COLLECTION_LIST_UNITS.each do |unit|
          after_unit[pos + unit.bytesize] = true if rest.start_with?(unit)
        end
      end
      if after_unit[pos]
        scan_collection_number_atoms(str, pos) { |next_pos| after_atom[next_pos] |= 2 }
      end
      pos += 1
    end

    if exact
      (after_atom[len] & 2).positive? ? len : nil
    else
      len.downto(1) { |idx| return idx if (after_atom[idx] & 2).positive? }
      nil
    end
  end

  def scan_collection_number_atoms(str, pos)
    rest = str.byteslice(pos..)
    if (dm = rest.match(COLLECTION_LEADING_DIGITS))
      yield pos + dm[0].bytesize
    else
      COLLECTION_NUMBER_WORDS.each do |word|
        yield pos + word.bytesize if rest.start_with?(word)
      end
    end
  end

  def exact_collection_range_token?(str)
    collection_range_match_length(str, exact: true).present?
  end

  def matches_compact_sequence_prefix?(candidate, raw_candidate: nil)
    return true if compact_abbrev_sequence_token?(candidate)
    return true if candidate.match?(COMPACT_LETTERED_UNIT_LIST)

    if COMPACT_SHORT_ABBREV_PREFIXES.any? do |prefix|
      next false unless candidate.start_with?(prefix) && candidate.bytesize > prefix.bytesize
      next false if prefix.end_with?("s") && compact_plural_unit_steals_s_word?(
        candidate.byteslice((prefix.bytesize - 1)..),
        raw_candidate ? raw_candidate.byteslice((prefix.bytesize - 1)..) : nil
      )

      rest = candidate.delete_prefix(prefix)
      next true if compact_leading_sequence_digits?(rest)
      next false if rest.bytesize == 1 && !rest.match?(/\A\d\z/)
      next false if COMPACT_DIGIT_OR_COMPOUND_ABBREV_PREFIXES.include?(prefix) &&
        !rest.match?(/\A\d/) &&
        compact_single_alpha_sequence_number?(rest)
      next true if !COMPACT_DIGIT_OR_COMPOUND_ABBREV_PREFIXES.include?(prefix) &&
        raw_candidate &&
        !compact_strong_unit_ordinary_word_excluded?(prefix, rest, raw_candidate.byteslice(prefix.bytesize..)) &&
        extract_leading_alpha_position(
          raw_candidate.byteslice(prefix.bytesize..),
          allow_large_roman: false,
          allow_upper_roman_tail: true,
          allow_single_upper_roman_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(prefix),
          allow_lower_roman: true,
          allow_single_lower_roman_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(prefix),
          allow_lower_cardinal_tail: true
        ).present?

      compact_sequence_number_suffix?(rest)
    end
      return true
    end

    COMPACT_SEQUENCE_PREFIXES.any? do |prefix|
      next false unless candidate.start_with?(prefix) && candidate.bytesize > prefix.bytesize
      next false if prefix.end_with?("s") && compact_plural_unit_steals_s_word?(
        candidate.byteslice((prefix.bytesize - 1)..),
        raw_candidate ? raw_candidate.byteslice((prefix.bytesize - 1)..) : nil
      )

      rest = candidate.delete_prefix(prefix)
      raw_after = raw_candidate ? raw_candidate.byteslice(prefix.bytesize..) : nil
      compact_leading_sequence_digits?(rest) ||
        compact_sequence_number_suffix?(rest) ||
        (raw_after.present? &&
          !compact_strong_unit_ordinary_word_excluded?(prefix, rest, raw_after) &&
          extract_leading_alpha_position(
            raw_after,
            allow_large_roman: false,
            allow_upper_roman_tail: true,
            allow_single_upper_roman_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(prefix),
            allow_lower_roman: true,
            allow_single_lower_roman_tail: COMPACT_STRONG_UPPER_ROMAN_UNITS.include?(prefix) || COMPACT_SINGLE_LOWER_ROMAN_PARTIAL_UNITS.include?(prefix),
            allow_lower_cardinal_tail: true
          ).present?)
    end
  end

  def compact_sequence_number_suffix?(rest)
    return false unless rest.ascii_only?
    return false if rest.empty? || rest.bytesize > 64
    return false if rest.match?(PUBLICATION_YEAR_TOKEN)
    return true if compact_single_sequence_number?(rest)

    len = rest.bytesize
    after_val = Array.new(len + 1, false)
    after_conn = Array.new(len + 1, false)
    after_letter_val = Array.new(len + 1, false)
    after_letter_conn = Array.new(len + 1, false)
    after_conn[0] = true

    pos = 0
    while pos < len
      if after_letter_conn[pos]
        byte = rest.getbyte(pos)
        if byte >= 97 && byte <= 122
          after_letter_val[pos + 1] = true
          after_val[pos + 1] = true
        end
      end

      if after_conn[pos]
        byte = rest.getbyte(pos)
        if byte >= 48 && byte <= 57
          end_pos = pos + 1
          while end_pos < len
            next_byte = rest.getbyte(end_pos)
            break unless next_byte >= 48 && next_byte <= 57

            end_pos += 1
          end
          after_val[end_pos] = true
        elsif byte >= 97 && byte <= 122
          max_end = [ pos + 15, len ].min
          end_pos = pos
          while end_pos < max_end
            next_byte = rest.getbyte(end_pos)
            break unless next_byte >= 97 && next_byte <= 122

            end_pos += 1
            after_val[end_pos] = true if compact_single_alpha_sequence_number?(rest.byteslice(pos...end_pos))
          end
          if pos.positive?
            rest_tail = rest.byteslice(pos..)
            COMPACT_LETTERED_UNIT_PATTERNS.each do |pat|
              next unless (lm = rest_tail.match(pat))

              after_val[pos + lm[0].bytesize] = true
              after_letter_val[pos + lm[0].bytesize] = true
            end
          end
        end
      end

      if after_val[pos]
        rest_tail = rest.byteslice(pos..)
        COMPACT_LETTERED_UNIT_PATTERNS.each do |pat|
          next unless (lm = rest_tail.match(pat))

          after_val[pos + lm[0].bytesize] = true
          after_letter_val[pos + lm[0].bytesize] = true
        end
        COMPACT_REPEATED_UNIT_PREFIXES.each do |unit|
          unit_end = pos + unit.bytesize
          next if unit_end >= len
          next unless rest.byteslice(pos, unit.bytesize) == unit

          after_conn[unit_end] = true
        end
        COMPACT_LIST_CONNECTORS.each do |connector|
          next_pos = pos + connector.bytesize
          next if next_pos >= len
          next unless rest.byteslice(pos, connector.bytesize) == connector

          after_conn[next_pos] = true
          after_letter_conn[next_pos] = true if after_letter_val[pos]
          COMPACT_REPEATED_UNIT_PREFIXES.each do |unit|
            unit_end = next_pos + unit.bytesize
            next if unit_end >= len
            next unless rest.byteslice(next_pos, unit.bytesize) == unit

            after_conn[unit_end] = true
          end
        end
      end

      pos += 1
    end

    after_val[len]
  end

  def compact_single_sequence_number?(token)
    return false if token.nil? || token.empty?
    return true if token.match?(/\A\d+\z/) && !token.match?(PUBLICATION_YEAR_TOKEN)

    compact_single_alpha_sequence_number?(token)
  end

  def compact_single_alpha_sequence_number?(token)
    return false if token.nil? || token.empty? || token.bytesize > 15
    return true if ENGLISH_CARDINAL_WORDS.include?(token)
    return false if COMPACT_SINGLE_LARGE_ROMAN.include?(token)
    return false unless token.match?(/\A[ivxlcdm]+\z/)

    SequenceMarker.neutralize("volume #{token}") != "volume #{token}"
  end

  def active_scene_group_disqualifying_words
    return SCENE_GROUP_DISQUALIFYING_WORDS if @book.comicbook?

    @active_scene_group_disqualifying_words ||= SCENE_GROUP_DISQUALIFYING_WORDS | NON_COMIC_DISQUALIFYING_WORDS
  end

  def active_non_bare_narrator_words
    return NON_BARE_NARRATOR_WORDS if @book.comicbook?

    @active_non_bare_narrator_words ||= NON_BARE_NARRATOR_WORDS | NON_COMIC_DISQUALIFYING_WORDS
  end

  def disqualifying_word?(word, disallowed_words)
    folded = word.ascii_only? ? word : ActiveSupport::Inflector.transliterate(word).downcase
    return true if exact_disqualifying_word?(word, disallowed_words)
    return true if folded != word && exact_disqualifying_word?(folded, disallowed_words)
    return true if word.match?(/\A\p{Cyrillic}+\z/) &&
      disallowed_words.include?("обзор") &&
      CYRILLIC_DISQUALIFYING_STEMS.any? { |stem| word.start_with?(stem) }
    return false if folded.length < 5

    return true if disallowed_words.include?("kritik") &&
      UNAMBIGUOUS_COMPOUND_DERIVATIVE_PREFIXES.any? { |prefix| folded.start_with?(prefix) && folded.bytesize >= prefix.bytesize + 3 }
    return true if matches_unambiguous_derivative_suffix?(folded, disallowed_words)
    return true if matches_prefixed_disqualifying_word?(folded, disallowed_words)

    frontier = [ folded ]
    seen = Set[folded]
    10.times do
      next_frontier = []
      frontier.each do |stem|
        compound_qualifier_step_candidates(stem).each do |candidate|
          break if seen.size >= 64
          next unless seen.add?(candidate)
          return true if exact_disqualifying_word?(candidate, disallowed_words)
          return true if matches_unambiguous_derivative_suffix?(candidate, disallowed_words)
          return true if matches_prefixed_disqualifying_word?(candidate, disallowed_words)

          next_frontier << candidate
        end
        break if seen.size >= 64
      end
      break if next_frontier.empty? || seen.size >= 64

      frontier = next_frontier
    end
    false
  end

  def compound_qualifier_step_candidates(stem)
    strip_compound_qualifier_candidates(stem) + strip_compound_prefix_candidates(stem)
  end

  def strip_compound_prefix_candidates(stem)
    return [] if stem == "audiobook" || stem == "audiobooks"

    candidates = []
    if (bitrate_match = stem.match(COMPACT_BITRATE_PREFIX))
      rest = stem.byteslice(bitrate_match.byteoffset(0).last..)
      candidates << rest if rest.bytesize >= 3
    end
    if (rev_match = stem.match(COMPACT_REVISION_PREFIX))
      rest = stem.byteslice(rev_match.byteoffset(0).last..)
      candidates << rest if rest.bytesize >= 3
    end
    COMPOUND_DERIVATIVE_PREFIXES.each do |prefix|
      next unless stem.start_with?(prefix) && stem.bytesize >= prefix.bytesize + 3

      candidates << stem.delete_prefix(prefix)
    end
    candidates
  end

  def strip_compound_qualifier_candidates(stem)
    decimal_khz = []
    [ COMPACT_DECIMAL_KHZ_3, COMPACT_DECIMAL_KHZ_2 ].each do |pattern|
      stripped = stem.sub(pattern, "")
      decimal_khz << stripped if stripped != stem && stripped.bytesize >= 3
    end
    return decimal_khz.uniq if decimal_khz.any?

    if stem.match?(COMPACT_HZ_UNIT)
      unit_stripped = stem.sub(COMPACT_HZ_UNIT, "")
      candidates = []
      if unit_stripped.match?(/\d{6}\z/) && unit_stripped.bytesize >= 9
        candidates << unit_stripped.byteslice(0...(unit_stripped.bytesize - 6))
      end
      if unit_stripped.match?(/\d{5}\z/) && unit_stripped.bytesize >= 8
        candidates << unit_stripped.byteslice(0...(unit_stripped.bytesize - 5))
      end
      if unit_stripped.match?(/\d{4}\z/) && unit_stripped.bytesize >= 7
        candidates << unit_stripped.byteslice(0...(unit_stripped.bytesize - 4))
      end
      return candidates.uniq if candidates.any?
    end

    if stem.match?(COMPACT_BITRATE_UNIT)
      unit_stripped = stem.sub(COMPACT_BITRATE_UNIT, "")
      candidates = []
      if unit_stripped.match?(/\d{3}\z/) && unit_stripped.bytesize >= 6
        candidates << unit_stripped.byteslice(0...(unit_stripped.bytesize - 3))
      end
      if unit_stripped.match?(/\d{2}\z/) && unit_stripped.bytesize >= 5
        candidates << unit_stripped.byteslice(0...(unit_stripped.bytesize - 2))
      end
      return candidates.uniq if candidates.any?
    end

    rev_stripped = stem.sub(COMPACT_REVISION_SUFFIX, "")
    return [ rev_stripped ] if rev_stripped != stem && rev_stripped.bytesize >= 3

    tech_suffix = COMPACT_TECHNICAL_SUFFIXES.find do |candidate|
      stem.end_with?(candidate) && stem.bytesize >= candidate.bytesize + 3
    end
    return [ stem.delete_suffix(tech_suffix) ] if tech_suffix

    suffix = COMPOUND_DERIVATIVE_SUFFIXES.find do |candidate|
      stem.end_with?(candidate) && stem.bytesize >= candidate.bytesize + 4
    end
    return [ stem.delete_suffix(suffix) ] if suffix

    digits_stripped = stem.sub(COMPACT_DIGITS_SUFFIX, "")
    return [ digits_stripped ] if digits_stripped != stem && digits_stripped.bytesize >= 3

    []
  end

  def matches_unambiguous_derivative_suffix?(word, disallowed_words)
    return true if word.end_with?("abridged") &&
      word.bytesize >= 9 &&
      !word.end_with?("unabridged", "nonabridged") &&
      exact_disqualifying_word?("abridged", disallowed_words)
    return true if word.end_with?("abbreviated") &&
      word.bytesize >= 12 &&
      !word.end_with?("unabbreviated", "nonabbreviated") &&
      exact_disqualifying_word?("abbreviated", disallowed_words)
    return false if word.length < 8

    UNAMBIGUOUS_COMPOUND_DERIVATIVE_SUFFIXES.any? do |suffix|
      word.end_with?(suffix) &&
        word.bytesize >= suffix.bytesize + 3 &&
        exact_disqualifying_word?(suffix, disallowed_words)
    end
  end

  def matches_prefixed_disqualifying_word?(word, disallowed_words)
    return false if word == "audiobook" || word == "audiobooks"

    COMPOUND_DERIVATIVE_PREFIXES.any? do |prefix|
      next false unless word.start_with?(prefix) && word.bytesize >= prefix.bytesize + 3

      rest = word.delete_prefix(prefix)
      exact_disqualifying_word?(rest, disallowed_words) ||
        matches_unambiguous_derivative_suffix?(rest, disallowed_words)
    end
  end

  def exact_disqualifying_word?(word, disallowed_words)
    return true if disallowed_words.include?(word)
    return true if word.length > 4 && word.end_with?("ies") && disallowed_words.include?("#{word.delete_suffix('ies')}y")
    return true if word.length > 3 && word.end_with?("es") && disallowed_words.include?(word.delete_suffix("es"))

    word.length > 3 && word.end_with?("s") && disallowed_words.include?(word.delete_suffix("s"))
  end

  def disqualifying_raw_token?(raw_token, disallowed_words, allowed_phrases: EMPTY_SET)
    downcased = raw_token.downcase
    return true if disqualifying_word?(downcased, disallowed_words)

    parts = raw_token
      .gsub(/([[:upper:]]+)([[:upper:]][[:lower:]])/, '\1 \2')
      .gsub(/([[:lower:]])([[:upper:]])/, '\1 \2')
      .downcase
      .scan(/[[:alpha:]]+/)
    return true if parts.length == 1 && parts.first != downcased && disqualifying_word?(parts.first, disallowed_words)
    return false unless parts.length >= 2

    contains_disqualifying_phrase?(parts, disallowed_words, allowed_phrases: allowed_phrases) ||
      parts.any? { |part| disqualifying_word?(part, disallowed_words) }
  end

  def contains_disqualifying_phrase?(words, disallowed_words = SERIES_DISQUALIFYING_WORDS, allowed_phrases: EMPTY_SET)
    normalized_words = words.flat_map { |word| word.split(APOSTROPHE_CHAR_PATTERN) }.reject(&:empty?)
    word_lists = [ normalized_words ]
    if normalized_words.length >= 3 && normalized_words.include?("s")
      merged = []
      dropped = []
      folded_prev = false
      normalized_words.each do |word|
        if word == "s" && merged.last && merged.last.length >= 2
          unless folded_prev
            merged[-1] = "#{merged[-1]}s"
            folded_prev = true
          end
        else
          merged << word
          dropped << word
          folded_prev = false
        end
      end
      word_lists << merged if merged != normalized_words
      word_lists << dropped if dropped != normalized_words && dropped != merged
    end

    word_lists.any? do |list|
      list.each_cons(2).any? do |pair|
        next false if allowed_phrases.include?(pair)

        DISQUALIFYING_PHRASES.include?(pair) || disqualifying_word?(pair.join, disallowed_words)
      end || list.each_cons(3).any? do |triple|
        DISQUALIFYING_PHRASES.include?(triple) ||
          DISQUALIFYING_PHRASES.include?([ "#{triple[0]}#{triple[1]}", triple[2] ]) ||
          DISQUALIFYING_PHRASES.include?([ triple[0], "#{triple[1]}#{triple[2]}" ])
      end
    end
  end

  def strip_bare_audiobook_narrator_tag(source)
    return source unless BARE_BRACKETED_NARRATOR_TAG.match?(source)

    sorted_spans = merge_spans(protected_title_spans(source))
    return source if sorted_spans.empty?

    stripped = false
    span_index = 0
    last_checked_pos = sorted_spans.first.end
    gap_clean = true

    source.gsub(BARE_BRACKETED_NARRATOR_TAG) do
      match = Regexp.last_match
      next match[0] if stripped

      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < sorted_spans.length && sorted_spans[span_index].end <= span.begin
      next match[0] if span_index < sorted_spans.length && spans_overlap?(span, sorted_spans[span_index])
      next match[0] if span_index.zero?

      if gap_clean && span.begin > last_checked_pos
        gap_slice = mask_spans_in_slice(
          source.byteslice(last_checked_pos...span.begin),
          sorted_spans,
          offset: last_checked_pos
        )
        gap_clean = bare_narrator_gap_clean?(gap_slice)
        last_checked_pos = span.begin
      end

      if !gap_clean || !plausible_bare_narrator_name?(match[:names])
        match[0]
      else
        stripped = true
        stripped_bracket_replacement(source, span_start, span_end)
      end
    end
  end

  CLEAR_NARRATOR_LIST_SEPARATOR = /
    \s*\n+\s*
    |
    \s*[;\uFF1B\u061B\/\\\uFF0F\u2044&\uFF06+\uFF0B|\uFF5C\u2022\u2023\u25E6\u2043\u2219\u00B7\u30FB\u3001\u2012-\u2015]\s*
    |
    \s+[\-\u2010\u2011]\s+
    |
    (?:[,\uFF0C]\s*|\s+)(?:(?i:and|und|et|en|og|och|oraz)|(?-i:y|e|и))\s+
  /x
  NARRATOR_GENERATIONAL_SUFFIX = /\A(?:jr|sr|ii|iii|iv|v|phd|md|esq|narrator|reader|author|editor|translator|illustrator|adapter|director|producer|host|cast)\.?\z/i
  NARRATOR_SUFFIX_TOKENS = %w[jr sr ii iii iv v phd md esq].to_set.freeze
  NARRATOR_CREDIT_NON_NAME_WORDS = %w[
    with as by feat featuring ft vs versus
    mit avec con com met med
    for from of the in on at to into or
    plus alongside plays playing played portrays portraying portrayed depicts depicting depicted
    acts acting acted is are was were aka alias
    als como comme come som jako
    starring stars starred introducing joining joined
    read reads narrated narrates voiced voices performed performs adapted directed produced edited translated illustrated presented presents introduced hosted hosts
    speaks speaking spoken tells telling told
    narrator narrators reader readers voice cast author authors editor editors translator translators illustrator illustrators adapter director producer host
    role character additional various ensemble troupe
    foreword afterword introduction preface epilogue prologue commentary interview interviewer
    full unabridged abridged dramatized dramatization audio audiobook edition
  ].to_set.freeze
  PERSON_NAME_WORD_TOKEN = /[\p{L}\p{M}]+(?:['\-\u2010\u2011][\p{L}\p{M}]+)*/
  PERSON_NAME_STRIP_JOINERS = /['\-\u2010\u2011\p{M}]/
  PLAUSIBLE_SINGLE_NARRATOR_CREDIT = /\A[\p{L}\p{M}\s.'\-\u2010\u2011]+\z/
  DANGLING_NARRATOR_HYPHEN = /(?:(?:\A|\s)[\-\u2010\u2011]|[\-\u2010\u2011](?:\s|\z)|[\-\u2010\u2011]{2})/
  ELIDED_NAME_PARTICLE_WORD = /\A[[:lower:]]{1,2}'[[:upper:]]/
  AUDIO_ONLY_RELEASE_NOISE_WORDS = %w[chaptered unabr wav alac].freeze
  UNAMBIGUOUS_AUDIO_LABEL_AFFIXES = %w[
    m4b m4a mp3 flac aax alac wma ac3 dts audiobook audiobooks audible unabr kbps khz cdrip
  ].freeze
  UNAMBIGUOUS_EBOOK_LABEL_AFFIXES = %w[
    epub azw3 azw fb2 pdf djvu kfx kf8 ebook ebooks kindle kobo nook
  ].freeze
  UNAMBIGUOUS_COMIC_LABEL_AFFIXES = %w[
    cbz cb7 cbt comicbook comicbooks graphicnovel graphicnovels
  ].freeze
  UNAMBIGUOUS_COMIC_CBR_SUBSTRINGS = %w[
    cbrscan scannedcbr scanscbr scancbr cbrc2c c2ccbr cbrnoads noadscbr
    cbrocr ocrcbr cbrcomic comiccbr cbrmanga mangacbr cbrgraphic graphiccbr
    cbrjpeg cbrjpg cbrpng cbrwebp cbrtiff cbrbmp cbrgif cbravif cbrjxl
  ].freeze
  COMIC_LABEL_CORE_COMPONENTS = %w[cbz cb7 cbt comic comics manga].freeze
  COMIC_LABEL_CORE_WITH_CBR_COMPONENTS = (COMIC_LABEL_CORE_COMPONENTS + %w[cbr]).freeze
  COMIC_SCAN_CBR_QUALIFIERS = %w[
    scan scanned scans scanner ocr c2c noads comic comics manga graphic
    dpi ppi px pixel pixels color colour bw grayscale greyscale monochrome
    jpg jpeg png webp avif tiff tif bmp gif jxl jp2 heic heif
  ].freeze
  COMIC_IMAGE_CORE_TOKEN = /\A(?:\d{2,4}(?:dpi|ppi|px|pixels?)|[1-9]\d{2,3}x[1-9]\d{2,3})/
  UNAMBIGUOUS_COMIC_CBR_IMAGE_PATTERN = /(?:\d{2,4}(?:dpi|ppi|px|pixels?)|[1-9]\d{2,3}x[1-9]\d{2,3})/
  COMIC_EXTRA_MODIFIER_TOKEN = /\A(?:[vq]\d|\d{2,4}(?:dpi|ppi|px|pixels?)|[1-9]\d{2,3}x[1-9]\d{2,3})/
  COMPACT_LANGUAGE_QUALIFIERS = %w[
    english german french spanish italian portuguese dutch polish russian
    swedish norwegian danish finnish czech turkish japanese chinese korean
    hungarian romanian bulgarian ukrainian greek vietnamese arabic hebrew hindi thai
    deutsch francais espanol italiano portugues nederlands polski
    truefrench swissgerman flemish castellano latino mandarin cantonese
    eng ger deu fre fra spa esp ita por dut nld pol rus jpn jap kor zho
    swe fin dan nor hun ukr tur vie vf vff vfq vfi multi dual
  ].freeze
  COMPACT_BENIGN_EDITION_AFFIXES = (
    %w[
      illustrated illustrations revised expanded updated remastered anniversary anniversay collectors collector
      commemorative definitive extended restored uncut uncensored
      hardcover paperback digital signed limited edition editions printing reissue reissues reprint reprints
      internetarchive ibooks ibook itunes ipad iphone icloud imprint
      inenglish infrench ingerman inspanish initalian indutch inrussian inpolish inportuguese injapanese inchinese inkorean
      first second third fourth fifth sixth seventh eighth ninth tenth eleventh twelfth
      thirteenth fourteenth fifteenth sixteenth seventeenth eighteenth nineteenth
      twentieth twentyfifth thirtieth fortieth fiftieth sixtieth seventieth seventyfifth
      eightieth ninetieth hundredth uk us
      unabridged retail repack proper deluxe special
      epub pdf mobi azw3 azw fb2 kf8 m4b m4a mp3 flac aac ogg opus wav cbz cbr cb7
    ] + COMPACT_LANGUAGE_QUALIFIERS
  ).uniq.sort_by { |w| -w.bytesize }.freeze
  COMPACT_BENIGN_SERIES_AFFIXES = (
    COMPACT_BENIGN_EDITION_AFFIXES +
    (COMPACT_TECHNICAL_QUALIFIERS - %w[discs disc disks disk cds cd])
  ).uniq.sort_by { |w| -w.bytesize }.freeze
  COMPACT_SEQUENCE_EDITION_SUFFIXES = (
    COMPACT_BENIGN_EDITION_AFFIXES + %w[annotated abridged complete newedition neweditions]
  ).uniq.sort_by { |w| -w.bytesize }.freeze
  COMPACT_BROAD_ONLY_AFFIXES = %w[annotated abridged complete ocr omnibus boxset collection newedition neweditions].freeze
  COMPACT_BROAD_SERIES_AFFIXES = (
    COMPACT_BENIGN_SERIES_AFFIXES + COMPACT_BROAD_ONLY_AFFIXES
  ).uniq.sort_by { |w| -w.bytesize }.freeze
  COMPACT_UPPERCASE_LANGUAGE_SUFFIX = /(?<=\d)(?-i:EN|NL|DE|FR|ES|IT|PT|RU|PL|CZ|BG)(?:(?i:ver|rev|v)\d+)?\z/
  COMPACT_UPPERCASE_TWO_LETTER_LANG = /(?-i:EN|NL|DE|FR|ES|IT|PT|RU|PL|CZ|BG)\z/
  COMPACT_DIRECT_TECH_UNIT_PREFIX = /\A(?:kbps|khz|kbit|hz|bit|bits|dpi|ppi|px|pixels?|fps|mb|gb|kb)(?![a-z])/i
  COMPACT_SUPPORTED_SHORT_BITRATES = %w[
    3072 2304 1536 1411 1024 768 640 512 448 384 320 256 224 192 160 128 112 96 80 64 56 48 32
  ].to_set.freeze
  COMPACT_SUPPORTED_SHORT_BITRATE_PATTERN = COMPACT_SUPPORTED_SHORT_BITRATES.sort_by { |s| -s.bytesize }.join("|").freeze
  COMPACT_STANDARD_KHZ_RATES = %w[
    192 176 96 88 48 44 32 24 22 16 11 8
  ].to_set.freeze
  COMPACT_STANDARD_KHZ_RATE_PATTERN = COMPACT_STANDARD_KHZ_RATES.sort_by { |s| -s.bytesize }.join("|").freeze
  COMPACT_STANDARD_SAMPLE_RATES = %w[
    192000 176400 96000 88200 48000 44100 32000 24000 22050 16000 11025 8000
  ].to_set.freeze
  COMPACT_STANDARD_SAMPLE_RATE_PATTERN = COMPACT_STANDARD_SAMPLE_RATES.sort_by { |s| -s.bytesize }.join("|").freeze
  COMPACT_STANDARD_BIT_DEPTHS = %w[8 16 24 32].to_set.freeze
  COMPACT_ORDINAL_PREFIX = /\A\d{1,3}(?:st|nd|rd|th)/
  COMPACT_ORDINAL_EDITION_HEADS = %w[
    editions edition anniversary anniversay revised updated expanded printing
    reissues reissue reprints reprint collectors collector deluxe special
    commemorative illustrated remastered definitive extended limited
  ].freeze
  COMPACT_LEADING_TECH_UNIT = /\A(?:kbps|khz|kbit|hz|bits?|dpi|ppi|fps|mb|gb|kb)/i
  COMPACT_LEADING_PUBLICATION_YEAR = /\A(?:1[4-9]\d{2}|20\d{2})/
  COMPACT_DIGITS_END_WITH_PUBLICATION_YEAR = /(?:1[4-9]\d{2}|20\d{2})\z/
  COMPACT_LEADING_BITRATE_METADATA = /\A(?:[1-9]\d{1,3}(?:kbps|kbit)|(?:#{COMPACT_STANDARD_KHZ_RATE_PATTERN})khz|(?:#{COMPACT_STANDARD_SAMPLE_RATE_PATTERN})hz|(?:32|24|16|8)bits?)/i
  COMPACT_LEADING_SHORT_BITRATE = /\A(?:#{COMPACT_SUPPORTED_SHORT_BITRATE_PATTERN})k/i
  COMPACT_LEADING_UPPER_LANG = /\A(?:EN|NL|DE|FR|ES|IT|PT|RU|PL|CZ|BG)/
  COMPACT_TWO_LETTER_LANG_PREFIX = /\A(?:en|nl|de|fr|es|it|pt|ru|pl|cz|bg)/i
  COMPACT_SERIES_REVISION_SUFFIX = /(?:(?<=\d)r|ver|rev|v)\d+\z/
  COMPACT_SERIES_STANDARD_BITRATE_SUFFIX = /(?:(?:#{COMPACT_SUPPORTED_SHORT_BITRATE_PATTERN})(?:kbps|kbit|k)|(?:#{COMPACT_STANDARD_KHZ_RATE_PATTERN})khz|(?:#{COMPACT_STANDARD_SAMPLE_RATE_PATTERN})hz)\z/
  COMPACT_SERIES_CODEC_BITRATE_SUFFIX = /(?<=mp3)\d{2,4}(?:kbps|khz|kbit)\z/
  COMPACT_SERIES_GENERIC_BITRATE_SUFFIX = /(?<![[:digit:]])(?<!mp)(?:[1-9]\d{1,3}(?:kbps|kbit)|(?:#{COMPACT_STANDARD_KHZ_RATE_PATTERN})khz|(?:#{COMPACT_STANDARD_SAMPLE_RATE_PATTERN})hz)\z/
  COMPACT_SERIES_BIT_DEPTH_SUFFIX = /(?:32|24|16|8)bits?\z/
  COMPACT_LETTERED_UNIT_LIST = /\A(?:side[a-z]|disc[a-np-rt-z]|disk[a-rt-z]|tape[a-z]|cassette[a-z]|reel[a-z]|part[a-rt-xz]|pt[a-z]|cd[a-rt-z])(?:(?:through|hasta|thru|and|plus|with|und|et|en|to)(?:side|disc|disk|tape|cassette|reel|part|pt|cd)?[a-z])+\z/
  COMPACT_SHORT_ABBREV_PREFIXES = %w[chaps chap secs bks pts eps sec ch bk pt ep].sort_by { |w| -w.bytesize }.freeze
  COMPACT_DIGIT_OR_COMPOUND_ABBREV_PREFIXES = %w[ch ep eps sec secs].to_set.freeze
  COMPACT_SERIES_VOLUME_UNIT_PREFIXES = (
    SequenceMarker::MARKER_WORDS.select(&:ascii_only?) +
    %w[
      volumes vols books bks bk tomes tomos livres libros livros
      bands parties partes parts pts pt number num no t v
    ]
  ).uniq.sort_by { |w| -w.bytesize }.freeze
  COMPACT_DIGITS_END_WITH_STANDARD_BITRATE = /(?:#{COMPACT_SUPPORTED_SHORT_BITRATE_PATTERN})\z/
  COMPACT_DIGITS_END_WITH_KHZ_RATE = /(?:#{COMPACT_STANDARD_KHZ_RATE_PATTERN})\z/
  COMPACT_DIGITS_END_WITH_SAMPLE_RATE = /(?:#{COMPACT_STANDARD_SAMPLE_RATE_PATTERN})\z/
  COMPACT_DIGITS_END_WITH_BIT_DEPTH = /(?:32|24|16|8)\z/
  COMPACT_EMBEDDED_EXPLICIT_RATIO_OR_RANGE = /(?:parts?|pts?|vols?|volumes?|books?|bks?|ch(?:aps?|apters?)?|eps?|episodes?|discs?|disks?|tapes?|tracks?|sides?|tomes?|tomos?|bands?|teils?)\d+(?:of|de|van|von|sur|di|to|thru|through|and|plus|with|bis|und|tot|en)\d+/
  COMPACT_EMBEDDED_PARTIAL_UNIT_DIGITS = /(?:parts?|chapters?|chaps?|episodes?|tracks?|discs?|disks?|tapes?|cassettes?|reels?|sides?)(\d+.*)\z/
  COMPACT_TAIL_TECH_BEFORE_LANG = /(?:kbps|khz|kbit|hz|bit|bits|(?:#{COMPACT_SUPPORTED_SHORT_BITRATE_PATTERN})k|mp3|m4b|m4a|flac|aac|ogg|opus|wav|epub|pdf|mobi|azw3|hq|hd|sd|lq|retail|repack|proper|unabridged|unabr|v\d+|rev\d+|ver\d+)\z/
  COMPACT_LEADING_LETTERED_LIST_PATTERN = /\A(?i:(?:side|disc|disk|tape|cassette|reel|part|pt|cd)[a-z])(?i:(?:through|hasta|thru|and|plus|with|und|et|en|to)(?:side|disc|disk|tape|cassette|reel|part|pt|cd)?[a-z])+(?=[A-Z0-9]|\z)/
  COMPACT_LEADING_LETTERED_UNIT_PATTERNS = [
    /\A(?i:side[a-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:disc[a-np-rt-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:disk[a-rt-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:tape[a-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:cassette[a-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:reel[a-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:part[a-rt-xz])(?=[A-Z0-9]|\z)/,
    /\A(?i:pt[a-z])(?=[A-Z0-9]|\z)/,
    /\A(?i:cd[a-rt-z])(?=[A-Z0-9]|\z)/
  ].freeze
  COMPACT_RANGE_OR_PARTIAL_CONNECTORS = %w[
    through hasta thru and plus with von bis und sur van tot del of to de di do et en og och oraz
  ].sort_by { |w| -w.bytesize }.freeze
  COMPACT_CARDINAL_TO_INT = begin
    map = {}
    CARDINAL_ONES.each_with_index { |w, idx| map[w] = idx + 1 }
    CARDINAL_TEENS.each_with_index { |w, idx| map[w] = idx + 10 }
    CARDINAL_TENS.each_with_index do |tens_word, t_idx|
      tens_val = (t_idx + 2) * 10
      map[tens_word] = tens_val
      CARDINAL_ONES.each_with_index { |ones_word, o_idx| map["#{tens_word}#{ones_word}"] = tens_val + o_idx + 1 }
    end
    map.freeze
  end
  COMPACT_CARDINAL_WORDS_DESC = COMPACT_CARDINAL_TO_INT.keys.sort_by { |w| -w.bytesize }.freeze
  COMPACT_COLLECTION_AFFIXES = %w[
    trilogy trilogies duology duologies tetralogy tetralogies quadrilogy quadrilogies
    quartet quartets pentalogy hexalogy heptalogy octology
    boxset boxsets boxedset omnibus omnibuses anthology anthologies compendium compendiums multipack megapack
  ].freeze
  COLLECTION_CARDINAL_COUNT_WORDS = (ENGLISH_CARDINAL_WORDS.to_a - %w[one]).sort_by { |w| -w.bytesize }.freeze
  COMPACT_COLLECTION_COUNT_ALT = (COLLECTION_CARDINAL_COUNT_WORDS + %w[dozen dozens several multiple many]).join("|").freeze
  COMPACT_COLLECTION_QUAL_ALT = "other|more|bonus|extra|additional|short|selected|collected|complete|uncollected|unpublished|unfinished|unseen|unreleased|second|third|fourth|fifth|new|rare|lost|early|deleted|missing|forgotten|hidden|secret|untold|classic|original"
  COMPACT_COLLECTION_QUAL_SET = COMPACT_COLLECTION_QUAL_ALT.split("|").to_set.freeze
  NARRATOR_WORK_INTRO_VERBS = %w[
    reads presents performs narrates recites interprets introduces tells
    reading presenting performing narrating reciting interpreting introducing telling
    read presented performed narrated recited interpreted introduced told
    voices voicing voiced recording recorded retells retelling retold
    speaks speaking spoke spoken playing played portrays portraying portrayed
    depicts depicting depicted acting acted hosting hosted
    delivers delivering delivered adapts adapting adapted directs directing directed
    produces producing produced editing edited translates translating translated
    illustrates illustrating illustrated starring starred covering
    sings singing
  ].to_set.freeze
  NARRATOR_AMBIGUOUS_CLAUSE_VERBS = %w[
    sang sung plays acts hosts stars covers covered edits records
    brings brought features featuring featured recounts recounting recounted
    writes writing wrote written
  ].to_set.freeze
  NARRATOR_TERMINAL_SUFFIX_PATTERN = /\A(?:jr|sr|ii|iii|iv|v|ph\.?d|m\.?d|esq)\.?\z/i
  NARRATOR_SURNAME_VERBS = %w[read reading].to_set.freeze
  COMPACT_COLLECTION_NOUN_PAIRS = [
    %w[story stories], %w[tale tales], %w[work works], %w[novella novellas], %w[novelette novelettes],
    %w[novel novels], %w[book books], %w[piece pieces], %w[essay essays], %w[poem poems],
    %w[adventure adventures], %w[mystery mysteries], %w[chronicle chronicles], %w[volume volumes],
    %w[part parts], %w[fable fables], %w[writing writings], %w[serial serials], %w[text texts],
    %w[play plays], %w[script scripts], %w[comic comics], %w[letter letters], %w[sketch sketches],
    %w[fragment fragments], %w[excerpt excerpts], %w[diary diaries], %w[journal journals],
    %w[memoir memoirs], %w[interview interviews], %w[manuscript manuscripts], %w[parable parables],
    %w[myth myths], %w[legend legends], %w[vignette vignettes]
  ].freeze
  COMPACT_COLLECTION_UNCOUNTABLE_NOUNS = %w[poetry fiction].freeze
  COMPACT_COLLECTION_PLURAL_NOUN_ALT = (COMPACT_COLLECTION_NOUN_PAIRS.map(&:last) + COMPACT_COLLECTION_UNCOUNTABLE_NOUNS).join("|").freeze
  COMPACT_COLLECTION_SINGULAR_NOUN_ALT = (COMPACT_COLLECTION_NOUN_PAIRS.map(&:first) + COMPACT_COLLECTION_UNCOUNTABLE_NOUNS).join("|").freeze
  COMPACT_COLLECTION_ADDITION_PATTERN = /
    (?:
      (?:
        (?:#{COMPACT_COLLECTION_COUNT_ALT}|[2-9]|[1-9]\d)(?:(?:#{COMPACT_COLLECTION_QUAL_ALT}){0,2}|(?:#{COMPACT_COLLECTION_QUAL_ALT})?[a-z]{3,16})
        |
        (?:#{COMPACT_COLLECTION_QUAL_ALT})(?:#{COMPACT_COLLECTION_QUAL_ALT}){0,2}
      )
      (?:#{COMPACT_COLLECTION_PLURAL_NOUN_ALT})
      |
      (?:other|bonus|extra|additional|another|one|1|an?|new|unpublished|unfinished|unseen|unreleased|second|third|rare|lost|original)(?:other|more|bonus|extra|additional|short|uncollected|unpublished|unfinished|unseen|unreleased|second|third|new|rare|lost|original){0,2}
      (?:#{COMPACT_COLLECTION_SINGULAR_NOUN_ALT})
    )
  /x
  COMPACT_COLLECTION_UNCONNECTED_SKIP_PREFIX = /\A(?:one|1|(?:new|an?)(?:#{COMPACT_COLLECTION_SINGULAR_NOUN_ALT})\z)/
  COMPACT_COLLECTION_ADDITION_LEFT_CONNECTORS = %w[and plus with und och oraz].freeze
  COMPACT_COLLECTION_CONNECTED_PLURAL_PATTERN = /(?:and|plus|with|und|och|oraz)(?:#{COMPACT_COLLECTION_PLURAL_NOUN_ALT}|#{COMPACT_COLLECTION_SINGULAR_NOUN_ALT})/
  COMPACT_COLLECTION_CONNECTED_QUALIFIED_PATTERN = /(?<conn>and|plus|with|und|och|oraz)(?<article>an?|the|one|1)?(?<mod>#{COMPACT_COLLECTION_QUAL_ALT}|[a-z]{3,16})(?:#{COMPACT_COLLECTION_PLURAL_NOUN_ALT}|#{COMPACT_COLLECTION_SINGULAR_NOUN_ALT})/
  TERMINAL_ONE_FILE_BRACKETED_TAG = /\A[\(\[]\s*(?:(?<digits>\p{Nd}{4})|(?:audiobook\s+)?zip)\s*[\)\]]\z/i
  ABBREVIATED_AUTHOR_EDGE_PUNCT = /\A[^\p{L}\p{N}]+|[^\p{L}\p{N}]+\z/
  AUTHOR_CONTINUATION_LEADING_MARKER = /\A(?:(?:and|und|et|en|og|och|oraz)[\s._]+|&[\s._]*|by(?:[\s:._\-–—]+|\z))/i
  COMPACT_EBOOK_INCOMPATIBLE_FORMAT_SUFFIXES = %w[m4b m4a mp3 flac aac ogg opus wav cbz cbr cb7].to_set.freeze
  COMPACT_AUDIO_INCOMPATIBLE_FORMAT_SUFFIXES = %w[epub pdf mobi azw3 azw fb2 kf8 cbz cbr cb7].to_set.freeze
  COMPACT_COMIC_INCOMPATIBLE_FORMAT_SUFFIXES = %w[epub pdf mobi azw3 azw fb2 kf8 m4b m4a mp3 flac aac ogg opus wav].to_set.freeze
  COMPACT_AMBIGUOUS_IMPRINT_FORMATS = %w[aac ogg opus wav].to_set.freeze
  AUTHOR_CONTINUATION_BRIDGE_TOKEN = /\A[._]*(?:by|and|und|et|en|og|och|oraz|&)[\s:._\-–—]*\z/i
  AUTHOR_CONTINUATION_BYLINE_SPLIT = /[\s._]+by[\s._:\-–—]+/i
  AUTHOR_CONTINUATION_TRAILING_BYLINE = /[\s._]+by[\s._]*\z/i
  AUTHOR_CONTINUATION_SEPARATORS = /\A[\s,;\-–—|\/•·]*/
  ILLUSTRATOR_CREDIT_PREFIX_LOOKAHEAD = /(?:[\(\[]\s*)?(?:illustrated|illus\.?)\s+by\b/i
  UNCORROBORATED_COMPACT_SERIES_GROUP_PATTERN = /\A(?<prefix>[A-Za-z]{3,})(?<num>0\d{1,3}|[1-9]\d{0,2})(?<tail>[A-Za-z]{3,}[A-Za-z0-9]*)\z/
  COMPACT_MULTI_UPPER_ROMAN_ALT = (COMPACT_STRICT_UPPER_ROMAN.to_a + %w[IV VI XL]).uniq.sort_by { |r| -r.bytesize }.join("|")
  UNCORROBORATED_COMPACT_ROMAN_SERIES_GROUP_PATTERN = /\A(?<prefix>(?:[A-Z][a-z]+){1,8})(?<roman>#{COMPACT_MULTI_UPPER_ROMAN_ALT}|I|V|X)(?<tail>(?:A[A-Z][a-z]|[A-Z][a-z])[A-Za-z0-9]*)\z/
  UNCORROBORATED_COMPACT_ACRONYM_ROMAN_GROUP_PATTERN = /\A(?<prefix>(?:[A-Z][a-z]+){1,8})(?<upper>[A-Z]{3,})(?<tail>[a-z][A-Za-z0-9]*)\z/
  UNCORROBORATED_COMPACT_UPPER_ROMAN_GROUP_PATTERN = /\A(?<prefix>(?:[A-Z][a-z]+){1,8})(?<upper>[A-Z]{5}[A-Za-z0-9]*)\z/
  COMPACT_UNCORROBORATED_ACRONYM_ROMAN_TAIL = /\A(?<roman>#{COMPACT_MULTI_UPPER_ROMAN_ALT}|I|V|X)(?<title>(?:A[A-Z][a-z]|[A-Z][a-z])[A-Za-z0-9]*)\z/
  COMPACT_ACRONYM_IMPRINT_ROMAN_TAIL = /\A(?:(?:#{COMPACT_MULTI_UPPER_ROMAN_ALT})(?:A[A-Z][a-z]|[A-Z][a-z]|\d|\z)|[IVX](?:A[A-Z][a-z]|[A-Z][a-z]|\d))/
  COMPACT_ACRONYM_ROMAN_META_TAIL = /\A(?<rom>#{COMPACT_MULTI_UPPER_ROMAN_ALT}|I|V|X)(?<meta>(?:[A-Za-z]{2}|[Mm]4[AaBb])[A-Za-z0-9]*)\z/
  COMPACT_ACRONYM_ROMAN_UPPER_TITLE_TAIL = /\A(?<rom>#{COMPACT_MULTI_UPPER_ROMAN_ALT}|I|V|X)(?<title>[A-Z]{3}[A-Za-z0-9]*)\z/
  COMPACT_ACRONYM_TERMINAL_ROMAN_EXCLUSIONS = %w[
    max mix tax fax box fox hex sex wax lux vex rex fix six dix pix nix pax aux sfx vfx mkv wav mov flv div rev dev nav suv pov gov lov nov
    ali api avi cgi chi cli deli dpi efi gui hifi ini lofi midi mini msi oci omni pci phi ppi psi sci scifi sdi semi sgi ski sli smi spi sri ssi tri tti uni uri vdi vti wifi wiki wmi
  ].to_set.freeze
  COMPACT_UPPER_ROMAN_MEDIAL_WORD_EXCLUSIONS = %w[
    frivolous frivolity frivolously private privacy universe universal university
    revision division obvious trivial driving driver activity deliver delivery
    leviathan anxiety elixir civilian pavilion advisory navigate environment
    reviewed survival survivor revival arrival festival carnival interval archival
    privilege shiver quiver sliver civilized civilization individual equivalent
    television supervision provision envision envious previous devious impervious
    oblivious convivial divinity proximity flexible reflexive complexity perplexity
    toxicity fixation mixture fixture sixteen sixty
  ].to_set.freeze
  COMPACT_COMIC_WARNING_PREFIXES = SCENE_GROUP_DISQUALIFYING_WORDS.select { |w| w.ascii_only? && w.bytesize >= 4 && !COMPACT_BENIGN_SERIES_AFFIXES.include?(w) }.sort_by { |w| -w.bytesize }.freeze
  COMPACT_NON_COMIC_WARNING_PREFIXES = (SCENE_GROUP_DISQUALIFYING_WORDS | NON_COMIC_DISQUALIFYING_WORDS).select { |w| w.ascii_only? && w.bytesize >= 4 && !COMPACT_BENIGN_SERIES_AFFIXES.include?(w) }.sort_by { |w| -w.bytesize }.freeze
  COMPACT_SERIES_IMPRINT_POSITION_PATTERN = /\A(?<imprint>[a-z]{2,20})(?<num>0\d{1,3}|[1-9]\d{0,2})(?<tail>[a-z0-9]*)\z/
  COMPACT_COLLECTION_TRAILING_WORDS = %w[included including inside bonus extra free].freeze
  COLLECTION_PHRASE_LEADING_MODIFIERS = (
    COLLECTION_CARDINAL_COUNT_WORDS +
    %w[other another more bonus extra additional selected collected complete uncollected unpublished unfinished several multiple many various assorted all both dozen dozens]
  ).to_set.freeze
  COLLECTION_PHRASE_MODIFIERS = (
    COLLECTION_PHRASE_LEADING_MODIFIERS.to_a +
    %w[short new one a an rare lost early deleted missing forgotten hidden secret untold classic original previously]
  ).to_set.freeze
  UNCONDITIONAL_COLLECTION_WORK_NOUNS = %w[
    stories tales works novels novellas novelettes
    books pieces essays poems adventures mysteries chronicles
    volumes vols parts plays scripts comics issues chapters editions
    ebooks audiobooks anthologies anthology compendiums compendium omnibuses omnibus
    collections sets packs bundles fables writings sketches
    fragments letters parables myths legends vignettes
    excerpts materials manuscripts interviews diaries journals memoirs
    poetry fiction nonfiction
  ].to_set.freeze
  COLLECTION_PHRASE_NOUNS = (
    UNCONDITIONAL_COLLECTION_WORK_NOUNS.to_a +
    %w[story tale work novel novella novelette book piece essay poem volume part play script comic issue chapter edition fable writing sketch fragment letter parable vignette excerpt material manuscript diary journal memoir interview prose drama verse verses lyrics folklore]
  ).to_set.freeze
  COLLECTION_UNIT_COMPONENTS = %w[
    book books bk bks novel novels novella novellas novelette novelettes series saga sagas cycle cycles
    volume volumes vol vols part parts pt pts tome tomes story stories tale tales works edition editions
    audiobook audiobooks ebook ebooks comic comics issue issues fable fables writings
  ].freeze
  COLLECTION_QUANTIFIER_COMPONENTS = (
    %w[complete collected full whole entire all mega multi super dozen double triple quad] +
    COLLECTION_CARDINAL_COUNT_WORDS
  ).uniq.freeze
  COLLECTION_CONTAINER_COMPONENTS = %w[
    collection collections pack packs set sets bundle bundles box boxed inone in1
  ].freeze
  COLLECTION_NEUTRAL_MODIFIERS = %w[
    retail proper repack deluxe special digital web hq hd unabridged abridged
    english german french spanish epub pdf mobi azw3 m4b mp3 flac cbz cbr
  ].freeze
  COLLECTION_NUMBER_WORDS = %w[
    three seven eight four five nine xiii viii one two six ten xiv xii vii iii xv xi ix vi iv ii x v i
  ].freeze
  COLLECTION_LIST_CONNECTORS = %w[
    through thru and plus with oraz und to et en og och
  ].freeze
  COLLECTION_LIST_UNITS = %w[
    audiobooks audiobook novellas novella volumes volume stories ebooks ebook
    novels novel comics comic issues issue books book parts part tomes tome
    tales tale discs disc story vols vol bks bk pts pt cds cd
  ].freeze
  COLLECTION_LEADING_DIGITS = /\A\d+/
  COLLECTION_LIST_UNIT_PREFIX = "(?:books?|bks?|novels?|novellas?|volumes?|vols?|parts?|pts?|tomes?|stories|story|tales?|issues?|discs?|cds?|ebooks?|audiobooks?|comics?)"
  COMPACT_LEADING_DIGIT_RANGE_CONTINUATION = /\A(?:#{COMPACT_RANGE_OR_PARTIAL_CONNECTORS.join("|")})(?:#{COLLECTION_LIST_UNIT_PREFIX}|v|t|no)?(?<digits>\d+)/
  COLLECTION_COUNT_PLURAL_UNIT = /\A(?:[2-9]|[1-9]\d)(?:books|novels|novellas|volumes|vols|stories|tales|works|editions|audiobooks|ebooks|comics|issues|parts|tomes|discs|cds)/
  COLLECTION_PHRASE_TOKEN = /\A(?:(?:set|pack|box|bundle|collection)of(?:#{COLLECTION_CARDINAL_COUNT_WORDS.join("|")}|dozen|[2-9]|[1-9]\d)|(?:#{COLLECTION_CARDINAL_COUNT_WORDS.join("|")}|all|[2-9]|[1-9]\d)in(?:one|1))/
  COLLECTION_DIGIT_TOKEN = /\A\d{1,2}/
  EBOOK_FILE_EXTENSIONS = %w[epub pdf mobi azw azw3 fb2 djvu kfx kf8].to_set.freeze
  COMIC_FILE_EXTENSIONS = %w[cbz cbr cb7 cbt].to_set.freeze
  MEDIUM_FILE_EXTENSION_PATTERN = /\.(?<ext>#{(AUDIO_FILE_EXTENSIONS.to_a + EBOOK_FILE_EXTENSIONS.to_a + COMIC_FILE_EXTENSIONS.to_a).uniq.join("|")})(?![[:alnum:]])/i
  COMPATIBLE_AUDIO_OR_ARCHIVE_EXTENSION = /\.(?:#{(AUDIO_FILE_EXTENSIONS.to_a + %w[zip]).uniq.join("|")})(?![[:alnum:]])/i
  DOT_CBR_TOKEN = /\.cbr(?![[:alnum:]])/i
  AUDIO_BITRATE_VALUE = "(?:\\d{2,4}[\\s._-]*(?:kbps|kb\\/s|kbit\\/s)|(?:32|48|56|64|80|96|112|128|160|192|224|256|320)(?:[\\s._-]*k)?)"
  INTERIOR_AUDIO_BITRATE_BEFORE = /(?:(?<![[:alnum:]])#{AUDIO_BITRATE_VALUE}|[\(\[]\s*#{AUDIO_BITRATE_VALUE}\s*[\)\]])\z/i
  INTERIOR_AUDIO_BITRATE_AFTER = /\A(?:[\s._-]+#{AUDIO_BITRATE_VALUE}(?![[:alnum:]])|[\s._-]*[\(\[]\s*\d{2,4}[\s._-]*(?:kbps|kb\/s|kbit\/s)\s*[\)\]])/i
  INTERIOR_BRACKETED_BITRATE_AFTER = /\A[\s._-]*[\(\[]\s*#{AUDIO_BITRATE_VALUE}\s*[\)\]]/i
  INTERIOR_CBR_PAIRED_OPEN_PAREN = /\(\s*#{AUDIO_BITRATE_VALUE}\z/i
  INTERIOR_CBR_PAIRED_OPEN_BRACKET = /\[\s*#{AUDIO_BITRATE_VALUE}\z/i
  INTERIOR_CBR_METADATA_AFTER = /\A[\s._]+(?<word>[A-Za-z][A-Za-z0-9]{1,30})(?![[:alnum:]])/
  INTERIOR_CBR_CONTINUATION_WORDS = %w[
    unabridged unabr abridged abr retail proper repack chaptered chapters
    stereo mono single multi audio audiobook m4b m4a mp3 flac aac ogg opus wav
    english german french spanish italian portuguese dutch polish russian
    deluxe special revised updated expanded illustrated remastered
    drmfree nodrm hires lossless
  ].to_set.freeze
  INTERIOR_CBR_SCENE_GROUP_START = /\A-(?<group_name>[A-Za-z][A-Za-z0-9]{1,30})(?![[:alnum:]])/i
  INTERIOR_CBR_CONTINUATION_START = /\A(?:[\s._]+|[\s._-]*[\(\[])/
  INTERIOR_CBR_SCENE_GROUP_AFTER = /\A-(?<group_name>[A-Za-z][A-Za-z0-9]{1,30})(?:-xpost)?(?:\.(?:zip|m4b|m4a|mp3|flac))?(?:\s*[\(\[][^\(\[\)\]]+[\)\]])*\s*\z/i
  AUDIO_LABEL_CORE_COMPONENTS = (
    AUDIO_FILE_EXTENSIONS.to_a +
    %w[ac3 dts vbr kbps kbit kbits khz audio audiobook audiobooks audible unabr cdrip lossless podcast vorbis heaac]
  ).uniq.freeze
  AUDIO_LABEL_MODIFIER_COMPONENTS = (
    (
      SCENE_GROUP_CHAIN_QUALIFIERS.to_a -
      %w[epub ebook pdf mobi azw3 azw fb2 cbz] +
      %w[
        cbr cd cds disc discs disk disks rip rips book books single file files
        mono stereo joint lame abr sbr lc he fdk ffmpeg itunes cue mka pcm
        pro drm nodrm drmfree hires lossy
        unabridged abridged chapters chaptered ch k bit bits hz
      ]
    ).select { |tok| tok.match?(/\A[a-z0-9]{2,}\z/) || tok == "k" } -
    AUDIO_LABEL_CORE_COMPONENTS
  ).uniq.freeze
  AUDIO_LABEL_QUALITY_TOKEN = /\A[vq]\d/
  AUDIO_LABEL_DIGIT_TOKEN = /\A\d{1,4}/
  EBOOK_LABEL_CORE_COMPONENTS = %w[
    epub mobi azw azw3 fb2 pdf djvu kfx kf8 ebook ebooks kindle kobo nook calibre
  ].freeze
  EBOOK_LABEL_MODIFIER_COMPONENTS = (
    (
      SCENE_GROUP_CHAIN_QUALIFIERS.to_a -
      AUDIO_LABEL_CORE_COMPONENTS -
      %w[cbr cbz] +
      %w[true scan scanned scans scanner raw ocr fixed reflowable layout converted conv drm nodrm drmfree pro retail proper repack rip rips web hq hd digital book books edition ed]
    ).select { |tok| tok.match?(/\A[a-z0-9]{2,}\z/) } -
    EBOOK_LABEL_CORE_COMPONENTS
  ).uniq.freeze
  COMIC_LABEL_MODIFIER_COMPONENTS = (
    EBOOK_LABEL_MODIFIER_COMPONENTS +
    COMIC_SCAN_CBR_QUALIFIERS +
    %w[full hi res hires dpi color colour bw grayscale cleaned restored]
  ).uniq.freeze
  COMIC_CBR_AUDIOBOOK_MODIFIERS = (COMIC_LABEL_MODIFIER_COMPONENTS + %w[cbr]).uniq.freeze
  UNPROTECTED_EBOOK_ONLY_CUE = /
    (?<![[:alnum:]])
    (?:
      epub(?:v?\d+)?|mobi(?:v?\d+)?|azw\d*|fb2|djvu|truepdf|scannedpdf|pdf|ebooks?|e-books?|kindle|kobo|nook|kfx|kf8
      |pocket[\s._-]+(?:edition|ed\.?)
    )
    (?![[:alnum:]])
  /ix
  UNPROTECTED_COMIC_ONLY_CUE = /(?<![[:alnum:]])(?:cbz|cb7|cbt)(?![[:alnum:]])/i
  UNPROTECTED_COMIC_OR_CBR_CUE = /(?<![[:alnum:]])(?:cbz|cb7|cbt|cbr)(?![[:alnum:]])/i
  UNPROTECTED_AUDIO_ONLY_CUE = /
    (?<![[:alnum:]])
    (?:
      #{AUDIO_FILE_EXTENSIONS.to_a.join("|")}
      |(?:audio|#{AUDIO_FILE_EXTENSIONS.to_a.join("|")})(?:cd|cds|disc|discs|rip|book|books)
      |cdrip|audible|unabr|audiobooks?|audio|vbr
      |kbps|kb\/s|kbit\/s|khz
      |cbr[\s._\-\u2010-\u2015]*\p{Nd}{2,4}
      |\p{Nd}{1,4}(?:[.,]\p{Nd}+)?[\s._\-\u2010-\u2015]*(?:kbps|kb\/s|kbit\/s|khz|cbr|cds?|discs?|hours?|hrs?|mins?|minutes?)
    )
    (?![[:alnum:]])
  /ix

  def compatible_trailing_extension?(ext_text)
    ext = ext_text.to_s.delete_prefix(".").downcase
    return true if ext == "zip"

    extension_matches_book_type?(ext)
  end

  def extension_matches_book_type?(ext)
    if @book.audiobook?
      AUDIO_FILE_EXTENSIONS.include?(ext)
    elsif @book.ebook?
      EBOOK_FILE_EXTENSIONS.include?(ext)
    elsif @book.comicbook?
      COMIC_FILE_EXTENSIONS.include?(ext)
    else
      true
    end
  end

  def bounded_before_slice(str, byte_end, max_bytes)
    start_pos = [ byte_end - max_bytes, 0 ].max
    start_pos += 1 while start_pos < byte_end && (str.getbyte(start_pos) & 0xC0) == 0x80
    str.byteslice(start_pos...byte_end)
  end

  def bounded_after_slice(str, byte_start, max_bytes)
    end_pos = [ byte_start + max_bytes, str.bytesize ].min
    end_pos -= 1 while end_pos > byte_start && end_pos < str.bytesize && (str.getbyte(end_pos) & 0xC0) == 0x80
    str.byteslice(byte_start...end_pos)
  end

  def conflicting_file_extension_for_book_type?(raw_title)
    return false unless @book.audiobook? || @book.ebook? || @book.comicbook?
    return false unless MEDIUM_FILE_EXTENSION_PATTERN.match?(raw_title)

    protected_spans = merge_spans(protected_metadata_spans(raw_title))
    last_compatible_ext_start = nil
    if @book.audiobook? && raw_title.match?(DOT_CBR_TOKEN)
      ext_span_index = 0
      raw_title.scan(COMPATIBLE_AUDIO_OR_ARCHIVE_EXTENSION) do
        ext_match = Regexp.last_match
        ext_start, ext_end = ext_match.byteoffset(0)
        ext_span = ext_start...ext_end
        ext_span_index += 1 while ext_span_index < protected_spans.length && protected_spans[ext_span_index].end <= ext_span.begin
        next if ext_span_index < protected_spans.length && spans_overlap?(ext_span, protected_spans[ext_span_index])

        last_compatible_ext_start = ext_start
      end
    end

    span_index = 0
    found = false
    raw_title.scan(MEDIUM_FILE_EXTENSION_PATTERN) do
      match = Regexp.last_match
      ext = match[:ext].downcase
      next if extension_matches_book_type?(ext)

      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
      next if span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])
      if ext == "cbr" && @book.audiobook?
        after_short = bounded_after_slice(raw_title, span_end, 40)
        next if after_short.match?(INTERIOR_AUDIO_BITRATE_AFTER)
        next if last_compatible_ext_start && last_compatible_ext_start >= span_end && after_short.match?(INTERIOR_BRACKETED_BITRATE_AFTER)

        before_short = bounded_before_slice(raw_title, span_start, 40)
        if before_short.match?(INTERIOR_AUDIO_BITRATE_BEFORE)
          next if after_short.match?(/\A\.[\p{L}\p{N}]/i)
          if (meta_after = after_short.match(INTERIOR_CBR_METADATA_AFTER)) &&
              INTERIOR_CBR_CONTINUATION_WORDS.include?(meta_after[:word].downcase)
            next
          end

          if (group_start = after_short.match(INTERIOR_CBR_SCENE_GROUP_START))
            if !disqualifying_scene_group?(group_start[:group_name]) &&
                ((last_compatible_ext_start && last_compatible_ext_start >= span_end) ||
                  (raw_title.bytesize - span_end <= 160 && raw_title.byteslice(span_end..).match?(INTERIOR_CBR_SCENE_GROUP_AFTER)))
              next
            end
          elsif last_compatible_ext_start && last_compatible_ext_start >= span_end
            next if after_short.match?(INTERIOR_CBR_CONTINUATION_START)
            next if after_short.match?(/\A\s*\)/) && before_short.match?(INTERIOR_CBR_PAIRED_OPEN_PAREN)
            next if after_short.match?(/\A\s*\]/) && before_short.match?(INTERIOR_CBR_PAIRED_OPEN_BRACKET)
          end
        end
      end

      found = true
      break
    end
    found
  end

  def unprotected_non_matching_format_cue?(raw_title)
    patterns = if @book.audiobook?
      [ UNPROTECTED_EBOOK_ONLY_CUE, UNPROTECTED_COMIC_ONLY_CUE ]
    elsif @book.ebook?
      [ UNPROTECTED_COMIC_OR_CBR_CUE ]
    elsif @book.comicbook?
      [ UNPROTECTED_EBOOK_ONLY_CUE ]
    else
      []
    end
    return false if patterns.empty?

    active = patterns.select { |pat| pat.match?(raw_title) }
    return false if active.empty?

    protected_spans = merge_spans(protected_metadata_spans(raw_title))
    active.any? do |pattern|
      span_index = 0
      matched = false
      raw_title.scan(pattern) do
        span_start, span_end = Regexp.last_match.byteoffset(0)
        span = span_start...span_end
        span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
        next if span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])

        matched = true
        break
      end
      matched
    end
  end

  def comic_year_cbr_match?(matched_text)
    return false unless @book.comicbook? && @parsed[:format] == :comicbook
    return false unless matched_text.match?(/\Acbr[\s._\-\u2010-\u2015]*\p{Nd}{4}\z|\A\p{Nd}{4}[\s._\-\u2010-\u2015]*cbr\z/i)

    digits = TitleKey.normalize_decimal_digits(matched_text.gsub(/[^\p{Nd}]/, ""))
    digits.match?(PUBLICATION_YEAR_TOKEN)
  end

  def unprotected_audio_format_cue_for_non_audiobook?(raw_title)
    return false if @book.audiobook?
    return false unless UNPROTECTED_AUDIO_ONLY_CUE.match?(raw_title)

    protected_spans = merge_spans(protected_metadata_spans(raw_title))
    span_index = 0
    found = false
    raw_title.scan(UNPROTECTED_AUDIO_ONLY_CUE) do
      match = Regexp.last_match
      span_start, span_end = match.byteoffset(0)
      span = span_start...span_end
      span_index += 1 while span_index < protected_spans.length && protected_spans[span_index].end <= span.begin
      next if span_index < protected_spans.length && spans_overlap?(span, protected_spans[span_index])
      next if comic_year_cbr_match?(match[0])

      found = true
      break
    end
    found
  end

  def normalize_narrator_nfc(text)
    str = text.to_s
    str.encoding == Encoding::UTF_8 && str.valid_encoding? ? str.unicode_normalize(:nfc) : str
  end

  def plausible_bare_narrator_name?(names)
    return false if recorded_series_matches_segment?(names)

    normalized_names = normalize_narrator_nfc(names).tr(SOURCE_SPAN_APOSTROPHES, "'").tr("\u2010\u2011", "-")
    return false unless plausible_person_name_tokens?(
      normalized_names.split,
      require_title_case: true,
      max_content_words: 3,
      disallowed_words: active_non_bare_narrator_words,
      count_hyphen_parts: true,
      allow_compact_initials: true
    )

    corroborated_narrator_match?(normalized_names)
  end

  def corroborated_narrator_entries
    @corroborated_narrator_entries ||= begin
      exact_names = []
      individual_names = []
      if @book.narrator.present?
        ex, ind = partition_narrator_entries(@book.narrator)
        exact_names.concat(ex)
        individual_names.concat(ind)
      end
      if @search_result.respond_to?(:provider_payload) && @search_result.provider_payload.is_a?(Hash)
        payload = @search_result.provider_payload
        raw_narrators = payload["narrator"] || payload[:narrator] || payload["narrators"] || payload[:narrators]
        Array.wrap(raw_narrators).each do |entry|
          text = entry.is_a?(Hash) ? (entry["name"] || entry[:name] || entry["fullName"] || entry[:fullName]) : entry
          next unless text.present?

          ex, ind = partition_narrator_entries(text)
          exact_names.concat(ex)
          individual_names.concat(ind)
        end
      end
      [ exact_names.reject(&:empty?).uniq, individual_names.reject(&:empty?).uniq ]
    end
  end

  def corroborated_narrator_names
    corroborated_narrator_entries.first
  end

  def whole_narrator_phrase_lists
    return [] if @book.narrator.blank?

    @whole_narrator_phrase_lists ||= TitleKey.new(SequenceMarker.neutralize(@book.narrator.to_s)).forms.map(&:split).reject(&:empty?).uniq
  end

  def recorded_narrator_phrase_lists
    whole_narrator_phrase_lists
  end

  def corroborated_series_names
    @corroborated_series_names ||= begin
      names = []
      names << @book.series.to_s.strip if @book.series.present?
      if @search_result.respond_to?(:provider_payload) && @search_result.provider_payload.is_a?(Hash)
        payload = @search_result.provider_payload
        raw_series = payload["series"] || payload[:series]
        Array.wrap(raw_series).each do |entry|
          text = entry.is_a?(Hash) ? (entry["name"] || entry[:name] || entry["title"] || entry[:title]) : entry
          names << text.to_s.strip if text.present?
        end
      end
      names.reject(&:empty?).uniq
    end
  end

  def corroborated_series_forms
    @corroborated_series_forms ||= corroborated_series_names.each_with_object(Set.new) do |recorded, forms|
      forms.merge(normalized_series_forms(recorded))
    end
  end

  def corroborated_series_match?(series_text)
    return false if corroborated_series_forms.empty?

    normalized_series_forms(series_text).any? { |form| corroborated_series_forms.include?(form) }
  end

  def partition_narrator_entries(raw)
    text = normalize_narrator_nfc(raw).gsub(/[\r\n\u0085\u2028\u2029\v\f]+/, "\n").gsub(/[\p{Zs}\t]+/, " ").strip
    return [ [], [] ] if text.empty?

    exact_entries = [ text ]
    individual_entries = []

    segments = text.split(CLEAR_NARRATOR_LIST_SEPARATOR).map do |seg|
      seg.sub(/\A[\s,\uFF0C]+/, "").sub(/[\s,\uFF0C]+\z/, "")
    end.reject(&:empty?)

    multi_segment = segments.length >= 2

    segments.each do |seg|
      exact_entries << seg
      if seg.include?(",") || seg.include?("\uFF0C")
        comma_parts = seg.split(/\s*[,\uFF0C]\s*/).map(&:strip).reject(&:empty?)
        if resolved_comma_narrator_list?(comma_parts, multi_segment: multi_segment)
          exact_entries.concat(comma_parts)
          individual_entries.concat(comma_parts)
        end
      else
        individual_entries << seg
      end
    end

    [ exact_entries.uniq, individual_entries.uniq ]
  end

  def resolved_comma_narrator_list?(comma_parts, multi_segment: false)
    return false if comma_parts.length < 2
    return true if comma_parts.all? { |part| standalone_narrator_entry_part?(part) }
    return false if comma_parts.any? { |part| part.match?(NARRATOR_GENERATIONAL_SUFFIX) }

    if comma_parts.length >= 3
      comma_parts.any? { |part| standalone_narrator_entry_part?(part) }
    else
      multi_segment && standalone_narrator_entry_part?(comma_parts.first)
    end
  end

  def standalone_narrator_entry_part?(part)
    words = part.split
    return false if words.length < 2

    words.count { |word| word.match?(/[[:alpha:]]/) && !NAME_PARTICLES.include?(word.downcase.delete(".")) } >= 2
  end

  def plausible_single_narrator_credit?(text)
    normalized = normalize_narrator_nfc(text).tr(SOURCE_SPAN_APOSTROPHES, "'").strip
    return false if normalized.empty?
    return false unless normalized.match?(PLAUSIBLE_SINGLE_NARRATOR_CREDIT)
    return false if normalized.match?(DANGLING_NARRATOR_HYPHEN)

    raw_words = normalized.scan(PERSON_NAME_WORD_TOKEN)
    return false if raw_words.length < 2

    has_upper = normalized.match?(/[[:upper:]]/)
    raw_words.none? do |word|
      down = word.downcase
      NARRATOR_CREDIT_NON_NAME_WORDS.include?(down) ||
        (has_upper && word.match?(/\A[[:lower:]]/) && !NAME_PARTICLES.include?(down) && !NARRATOR_SUFFIX_TOKENS.include?(down) && !word.match?(ELIDED_NAME_PARTICLE_WORD))
    end
  end

  def corroborated_narrator_index
    @corroborated_narrator_index ||= begin
      exact_names, individual_names = corroborated_narrator_entries
      phrase_set = Set.new
      exact_names.each do |recorded|
        phrase_lists_for(recorded).each { |tokens| phrase_set << tokens }
      end
      abbr_keys = Set.new
      individual_names.each do |recorded|
        next unless plausible_single_narrator_credit?(recorded)

        tokens, interior_hyphen = normalized_person_name_tokens_with_flags(recorded)
        next if interior_hyphen

        add_narrator_abbreviation_keys(abbr_keys, tokens)
      end
      [ phrase_set, abbr_keys ]
    end
  end

  def add_narrator_abbreviation_keys(abbr_keys, tokens)
    return if tokens.length < 2 || tokens.length > 5
    return if NARRATOR_SUFFIX_TOKENS.include?(tokens.last)

    first = tokens.first
    mids = tokens[1...-1]
    last = tokens.last
    first_tag = first.length == 1 ? :init : :full
    if mids.empty?
      abbr_keys << [ :no_mid, first_tag, first, last ]
      abbr_keys << [ :no_mid, :full_init, first[0], last ] if first.length > 1
    else
      if first.length > 1 && mids.all? { |mid| mid.length == 1 }
        abbr_keys << [ :drop_mids, :full, first, last ]
        abbr_keys << [ :drop_mids, :full_init, first[0], last ]
      end
      mid_inits = mids.map { |mid| mid[0] }
      abbr_keys << [ :exact_mids, first_tag, first, mids, last ]
      abbr_keys << [ :exact_mids, :full_init, first[0], mids, last ] if first.length > 1
      abbr_keys << [ :mid_inits, first_tag, first, mid_inits, last ]
      abbr_keys << [ :mid_inits, :full_init, first[0], mid_inits, last ] if first.length > 1
      if mids.all? { |mid| mid.length == 1 }
        abbr_keys << [ :rec_mid_inits, first_tag, first, mids, last ]
        abbr_keys << [ :rec_mid_inits, :full_init, first[0], mids, last ] if first.length > 1
      end
    end
  end

  def corroborated_narrator_match?(names)
    phrase_set, abbr_keys = corroborated_narrator_index
    return false if phrase_set.empty? && abbr_keys.empty?

    candidate_forms = TitleKey.new(SequenceMarker.neutralize(names.to_s)).phrase_forms
    return false if candidate_forms.empty?
    return true if candidate_forms.any? { |form| phrase_set.include?(form.tokens) }

    candidate_tokens = normalized_person_name_tokens(names)
    return false if candidate_tokens.length < 2

    narrator_abbreviation_lookup_keys(candidate_tokens).any? { |key| abbr_keys.include?(key) }
  end

  def narrator_abbreviation_lookup_keys(tokens)
    first = tokens.first
    mids = tokens[1...-1]
    last = tokens.last
    keys = []
    if mids.empty?
      if first.length == 1
        keys << [ :no_mid, :init, first, last ]
        keys << [ :no_mid, :full_init, first, last ]
        keys << [ :drop_mids, :full_init, first, last ]
      else
        keys << [ :no_mid, :full, first, last ]
        keys << [ :no_mid, :init, first[0], last ]
        keys << [ :drop_mids, :full, first, last ]
      end
    else
      first_pairs = first.length == 1 ? [ [ :init, first ], [ :full_init, first ] ] : [ [ :full, first ], [ :init, first[0] ] ]
      if mids.all? { |mid| mid.length == 1 }
        keys << (first.length > 1 ? [ :no_mid, :full, first, last ] : [ :no_mid, :full_init, first, last ])
        first_pairs.each do |tag, fk|
          keys << [ :mid_inits, tag, fk, mids, last ]
        end
      else
        mid_inits = mids.map { |mid| mid[0] }
        first_pairs.each do |tag, fk|
          keys << [ :exact_mids, tag, fk, mids, last ]
          keys << [ :rec_mid_inits, tag, fk, mid_inits, last ]
        end
      end
    end
    keys
  end

  def normalized_person_name_tokens(text)
    normalized_person_name_tokens_with_flags(text).first
  end

  def normalized_person_name_tokens_with_flags(text)
    raw_str = normalize_narrator_nfc(text).tr(SOURCE_SPAN_APOSTROPHES, "'")
    raw_tokens = raw_str.scan(PERSON_NAME_WORD_TOKEN)
    return [ [], false ] if raw_tokens.empty?

    interior_hyphen = raw_tokens.length >= 3 && raw_tokens[1...-1].any? { |tok| tok.match?(/[\-\u2010\u2011]/) }

    has_lower = raw_str.match?(/[[:lower:]]/)
    expanded = raw_tokens.each_with_index.flat_map do |tok, idx|
      if has_lower && idx.zero? && raw_tokens.length >= 2 && tok.match?(/\A[[:upper:]]{2,3}\z/)
        tok.chars
      else
        [ tok ]
      end
    end

    cleaned = expanded.map { |tok| tok.downcase.gsub(PERSON_NAME_STRIP_JOINERS, "") }.reject(&:empty?)
    if cleaned.any? { |token| !token.ascii_only? && ActiveSupport::Inflector.transliterate(token).delete("?").empty? }
      return [ collapse_compound_surname(cleaned), interior_hyphen ]
    end

    transliterated = cleaned.map { |token| ActiveSupport::Inflector.transliterate(token).gsub(/[^a-z]/, "") }.reject(&:empty?)
    [ collapse_compound_surname(transliterated), interior_hyphen ]
  end

  def collapse_compound_surname(tokens)
    return tokens if tokens.length < 3

    surname_start = tokens.length - 1
    while surname_start > 1 && NARRATOR_SUFFIX_TOKENS.include?(tokens[surname_start])
      surname_start -= 1
    end
    while surname_start > 1 && NAME_PARTICLES.include?(tokens[surname_start - 1])
      surname_start -= 1
    end
    return tokens if surname_start == tokens.length - 1

    tokens[0...surname_start] + [ tokens[surname_start..].join(" ") ]
  end

  def recorded_series_matches_segment?(segment)
    return false if @book.series.blank?

    phrase_spans_for_phrases(segment, recorded_series_span_phrases).any?
  end

  def plausible_person_name_tokens?(raw_tokens, require_title_case:, max_content_words:, disallowed_words:, count_hyphen_parts: false, reject_languages: true, allow_compact_initials: false)
    return false unless raw_tokens.length.between?(2, 5)

    content_words = []
    leading_article = false

    raw_tokens.each_with_index do |token, index|
      downcased = token.downcase
      if index.positive? && index < raw_tokens.length - 1 && NAME_PARTICLES.include?(downcased)
        return false if require_title_case && !token.match?(/\A(?:[[:lower:]]+|[[:upper:]][[:lower:]]+)\.?\z/)

        next
      end

      if !require_title_case && index.zero? && downcased == "an" && raw_tokens.length == 2
        leading_article = true
        next
      end

      if allow_compact_initials && index == raw_tokens.length - 1 && index >= 2 && token.match?(/\A(?:Jr|Sr|Esq)\.\z/)
        next
      end

      if allow_compact_initials && index.zero? &&
          token.match?(/\A[[:upper:]]{2,3}\z/) &&
          !disqualifying_word?(downcased, disallowed_words) &&
          !RELEASE_NOISE_WORDS_SET.include?(downcased) &&
          !SequenceMarker::MARKER_WORDS.include?(downcased)
        next
      end

      if initial_name_token?(token, require_title_case: require_title_case)
        leading_article = true if index.zero? && downcased == "a"
        next
      end

      if index.zero?
        first_parts = token.split(/[-.'’‘]+/).reject(&:empty?)
        if first_parts.length >= 2
          head = first_parts.first.downcase
          return false if %w[the of for with from to by in on at as or].include?(head)

          if %w[a an].include?(head)
            tail_parts = first_parts.drop(1).sum { |segment| segment.length == 1 ? 0 : explicit_name_part_count(segment) }
            leading_article = true if tail_parts.positive?
          end
        end
      end

      if (surname = initialed_surname_token(token, require_title_case: require_title_case))
        content_words.concat(count_hyphen_parts ? surname.split("-") : [ surname ])
        next
      end

      if regular_name_token?(token, require_title_case: require_title_case)
        content_words.concat(count_hyphen_parts ? token.split("-") : [ token ])
        next
      end

      return false
    end

    return false unless content_words.length.between?(1, max_content_words)
    return false if leading_article && content_words.sum { |word| explicit_name_part_count(word) } >= 2

    all_words = content_words.flat_map { |word| word.downcase.scan(/[[:alpha:]]+/) }
    joined_words = content_words.map { |word| word.downcase.delete("-") }
    raw_text = raw_tokens.join(" ")
    raw_words = raw_text.downcase.scan(/[[:alpha:]]+/)
    return false if contains_sequence_marker?(raw_text, raw_tokens, raw_words)
    return false if collection_phrase_segment?(raw_tokens)
    return false if contains_disqualifying_phrase?(all_words, disallowed_words)
    return false if joined_words.any? { |word| disqualifying_word?(word, disallowed_words) }
    return false if content_words.any? { |word| disqualifying_raw_token?(word, disallowed_words) }

    return false if reject_languages && ReleaseParserService.detect_languages(raw_text).any?

    all_words.none? do |part|
      disqualifying_word?(part, disallowed_words) ||
        compact_sequence_marker_token?(part) ||
        RELEASE_STOPWORDS.include?(part) ||
        RELEASE_NOISE_WORDS_SET.include?(part) ||
        SequenceMarker::MARKER_WORDS.include?(part)
    end
  end

  def collection_phrase_segment?(raw_tokens)
    words = raw_tokens.flat_map { |token| token.downcase.scan(/[[:alpha:]\d]+/) }
    return false if words.empty?
    return true if words.any? { |word| UNCONDITIONAL_COLLECTION_WORK_NOUNS.include?(word) }
    return false if words.length < 2
    return true if COLLECTION_PHRASE_LEADING_MODIFIERS.include?(words.first) || words.first.match?(/\A(?:[2-9]|[1-9]\d+)\z/)

    words.each_cons(2).any? do |left, right|
      (COLLECTION_PHRASE_MODIFIERS.include?(left) || left.match?(/\A(?:[2-9]|[1-9]\d+)\z/)) &&
        COLLECTION_PHRASE_NOUNS.include?(right)
    end
  end

  def initial_name_token?(token, require_title_case:)
    if require_title_case
      token.match?(/\A(?:[[:upper:]]\.){1,3}\z/) ||
        (token.match?(/\A[[:upper:]]\z/) && token != "A")
    else
      token.match?(/\A(?:[[:alpha:]]\.){1,3}[[:alpha:]]?\z/) || token.match?(/\A[[:alpha:]]\z/)
    end
  end

  def initialed_surname_token(token, require_title_case:)
    pattern = if require_title_case
      /\A(?:[[:upper:]]\.){1,2}(?<surname>[[:alpha:]'’‘-]+)\z/
    else
      /\A(?:[[:alpha:]]\.){1,2}(?<surname>[[:alpha:]][[:alpha:]'’‘-]+)\.?\z/
    end
    match = token.match(pattern)
    return nil unless match
    return nil if require_title_case && !regular_name_token?(match[:surname], require_title_case: true)

    match[:surname]
  end

  def regular_name_token?(token, require_title_case:)
    return false if token.include?(".") || token.match?(/['’‘]s\z/i)

    if require_title_case
      return false if token.start_with?("-") || token.end_with?("-") || token.include?("--")

      token.split("-").each_with_index.all? do |part, idx|
        part.match?(TITLE_CASE_NAME_SEGMENT) ||
          (idx.positive? && NAME_PARTICLES.include?(part.downcase) && part.match?(/\A[[:lower:]]+\z/))
      end
    else
      token.match?(/\A[[:alpha:]][[:alpha:]'’‘-]+\z/)
    end
  end

  def merge_spans(spans)
    spans.sort_by(&:begin).each_with_object([]) do |span, merged|
      if merged.last && spans_overlap?(merged.last, span)
        merged[-1] = merged.last.begin...[ merged.last.end, span.end ].max
      else
        merged << span
      end
    end
  end

  def book_title_variant_span_phrases
    @book_title_variant_span_phrases ||= normalized_span_phrases_for_texts(SearchTitleVariantService.call(@book.title))
  end

  def recorded_narrator_span_phrases
    @recorded_narrator_span_phrases ||= @book.narrator.present? ? normalized_span_phrases_for_texts([ @book.narrator ]) : []
  end

  def extra_exempt_span_phrases
    @extra_exempt_span_phrases ||= normalized_span_phrases_for_texts([ @book.narrator, @book.author ].compact_blank)
  end

  def protected_title_phrases
    @protected_title_phrases ||= normalized_span_phrases_for_texts(comparable_titles)
  end

  def recorded_series_span_phrases
    @recorded_series_span_phrases ||= normalized_span_phrases_for_texts(recorded_series_span_texts)
  end

  def trailer_metadata_span_phrases
    @trailer_metadata_span_phrases ||= (recorded_series_span_phrases + extra_exempt_span_phrases).uniq
  end

  def protected_title_spans(source)
    phrase_spans_for_phrases(source, protected_title_phrases)
  end

  def protected_metadata_spans(source)
    narrator_phrases = recorded_narrator_phrase_lists
    wanted_phrases = (protected_title_phrases + author_phrase_lists + series_phrase_lists + narrator_phrases).reject(&:empty?).uniq
    phrase_spans_for_phrases(source, wanted_phrases)
  end

  def protected_non_title_metadata_spans(source, include_abbreviated_author: false)
    narrator_phrases = recorded_narrator_phrase_lists
    author_phrases = include_abbreviated_author ? author_phrase_lists + abbreviated_author_phrase_lists : author_phrase_lists
    wanted_phrases = (author_phrases + series_phrase_lists + narrator_phrases).reject(&:empty?).uniq
    phrase_spans_for_phrases(source, wanted_phrases)
  end

  def abbreviated_author_phrase_lists
    return [] if @book.author.blank?

    @abbreviated_author_phrase_lists ||= SearchTitleVariantService.call(@book.author).flat_map do |variant|
      TitleKey.new(SequenceMarker.neutralize(variant)).forms.map(&:split).flat_map do |tokens|
        next [] unless tokens.length >= 2

        surname = tokens.last
        given_initials = tokens[0...-1].map { |token| token[0] }
        [
          [ given_initials.first, surname ],
          [ *given_initials, surname ],
          [ surname, given_initials.first ],
          [ surname, *given_initials ]
        ]
      end
    end.reject(&:empty?).uniq
  end

  def normalized_span_phrases_for_texts(texts)
    texts.flat_map { |text| TitleKey.new(SequenceMarker.neutralize(text.to_s)).forms.map(&:split) }.reject(&:empty?).uniq
  end

  def phrase_spans_for_texts(source, texts)
    phrase_spans_for_phrases(source, normalized_span_phrases_for_texts(texts))
  end

  def phrase_spans_for_phrases(source, wanted_phrases)
    return [] if wanted_phrases.empty?

    cache = {}
    stripped_cache = {}
    source_tokens = byte_folded_source_tokens(source, SOURCE_SPAN_TOKEN, cache)
    spans = match_phrase_byte_spans(neutralize_span_tokens(source_tokens, source), wanted_phrases)
    spans.concat(match_phrase_byte_spans(source_tokens, wanted_phrases))
    stripped_tokens = byte_folded_source_tokens(source, SOURCE_SPAN_STRIPPED_TOKEN, stripped_cache, stripped: true)
    spans.concat(match_phrase_byte_spans(neutralize_span_tokens(stripped_tokens, source), wanted_phrases))
    spans.concat(match_phrase_byte_spans(stripped_tokens, wanted_phrases))
    if source.match?(/[#{SOURCE_SPAN_APOSTROPHES}]/)
      split_tokens = byte_folded_source_tokens(source, SOURCE_SPAN_SPLIT_TOKEN, cache)
      spans.concat(match_phrase_byte_spans(neutralize_span_tokens(split_tokens, source), wanted_phrases))
      spans.concat(match_phrase_byte_spans(split_tokens, wanted_phrases))
    end
    spans
  end

  def neutralize_span_tokens(tokens, source)
    result = []
    index = 0
    while index < tokens.length
      current = tokens[index]
      nxt = tokens[index + 1]
      if nxt &&
          !source.byteslice(current[2]...nxt[1]).match?(/[\(\[\)\]]/) &&
          (number = span_marker_number(tokens, index, source))
        result << [ SequenceMarker::NEUTRAL_MARKER, current[1], current[2], current[3] ]
        result << [ number, nxt[1], nxt[2], nxt[3] ]
        index += 2
      elsif (glued_number = glued_span_marker_number(current[3]))
        result << [ SequenceMarker::NEUTRAL_MARKER, current[1], current[2], current[3] ]
        result << [ glued_number, current[1], current[2], current[3] ]
        index += 1
      else
        result << current
        index += 1
      end
    end
    result
  end

  def span_marker_number(tokens, index, source)
    current = tokens[index]
    word = current[0]
    return nil unless word == "t" || SequenceMarker::MARKER_WORDS.include?(word)
    if current[1].positive?
      prefix_start = [ current[1] - 8, 0 ].max
      return nil if source.byteslice(prefix_start...current[1]).scrub.match?(/[A-Za-z]['`´’‘]\z/)
    end

    nxt = tokens[index + 1]
    return nil unless potential_sequence_number?(word, nxt)

    max_lookahead = [ index + 10, tokens.length - 1 ].min
    lookahead_index = [ index + 2, max_lookahead ].min
    lookahead_index += 1 while lookahead_index < max_lookahead && tokens[lookahead_index][3].length == 1
    slice = source.byteslice(current[1]...tokens[lookahead_index][2])
    neutralized = SequenceMarker.neutralize(slice)
    match = neutralized.match(/\A#{SequenceMarker::NEUTRAL_MARKER} (\d+)(?![[:alnum:]])/)
    match && match[1]
  end

  def potential_sequence_number?(word, nxt)
    raw = nxt[3]
    return true if raw.match?(/\A\d+\z/) || raw.match?(/\A[ivxlcdm]+\z/i)

    word != "t" && SequenceMarker::NUMBER_WORDS.key?(nxt[0])
  end

  def glued_span_marker_number(word)
    return nil unless word.match?(/\d\z/)

    neutralized = SequenceMarker.neutralize(word)
    return nil unless neutralized.start_with?("#{SequenceMarker::NEUTRAL_MARKER} ")

    number = neutralized.delete_prefix("#{SequenceMarker::NEUTRAL_MARKER} ")
    number if number.match?(/\A\d+\z/)
  end

  def match_phrase_byte_spans(tokens, wanted_phrases)
    return [] if tokens.empty?

    spans = []
    wanted_phrases.each do |wanted|
      next if wanted.length > tokens.length

      lps = kmp_prefix_table(wanted)
      matched = 0
      tokens.each_with_index do |token, index|
        word = token[0]
        matched = lps[matched - 1] while matched.positive? && word != wanted[matched]
        matched += 1 if word == wanted[matched]
        next unless matched == wanted.length

        start_index = index - wanted.length + 1
        spans << (tokens[start_index][1]...tokens[index][2])
        matched = lps[matched - 1]
      end
    end
    spans
  end

  def kmp_prefix_table(pattern)
    lps = Array.new(pattern.length, 0)
    length = 0
    index = 1
    while index < pattern.length
      if pattern[index] == pattern[length]
        length += 1
        lps[index] = length
        index += 1
      elsif length.positive?
        length = lps[length - 1]
      else
        index += 1
      end
    end
    lps
  end

  def byte_folded_source_tokens(source, pattern, cache, stripped: false)
    tokens = []
    source.scan(pattern) do
      match = Regexp.last_match
      byte_start, byte_end = match.byteoffset(0)
      raw = match[0]
      if stripped
        leading = raw[/\A[^\p{L}\p{N}\p{M}]+/]
        trailing = raw[/[^\p{L}\p{N}\p{M}]+\z/]
        byte_start += leading.bytesize if leading
        byte_end -= trailing.bytesize if trailing
        next if byte_start >= byte_end
      end
      norm = cache[raw] ||= stripped ? TitleKey.new(raw).stripped : TitleKey.new(raw).canonical.delete(" ")
      tokens << [ norm, byte_start, byte_end, raw ] unless norm.empty?
    end
    tokens
  end

  def strip_author_credit(title, author:, protected_title: nil)
    source = title.to_s
    return source if author.blank? || source.empty?

    cache_key = [ source, author, protected_title ]
    return @last_author_credit_result if @last_author_credit_key == cache_key

    safe_source = source.valid_encoding? ? source : source.scrub
    tokens = normalize_author_credit_marker_tokens(author_credit_byte_tokens(safe_source))

    protected_spans = merge_already_sorted_spans(
      match_sorted_phrase_byte_spans(tokens, author_credit_phrase_forms(protected_title))
    )
    phrase_author_spans = match_sorted_phrase_byte_spans(tokens, author_credit_phrase_forms(author))
    initial_author_spans = initial_credit_byte_spans(safe_source, author)
    candidate_author_spans = merge_sorted_span_lists(phrase_author_spans, initial_author_spans)

    author_spans = merge_already_sorted_spans(
      reject_overlapping_sorted_spans(candidate_author_spans, protected_spans)
    )
    result = author_spans.empty? ? source : mask_byte_spans_with_space(safe_source, author_spans)

    @last_author_credit_key = cache_key
    @last_author_credit_result = result
  end

  def author_credit_phrase_forms(phrase)
    return [] if phrase.blank?

    @author_credit_phrase_forms ||= {}
    @author_credit_phrase_forms[phrase] ||= TitleKey.new(phrase.to_s).forms.filter_map do |form|
      normalize_author_credit_marker_tokens(form.split).presence
    end.uniq
  end

  def normalize_author_credit_marker_tokens(tokens)
    result = []
    index = 0
    while index < tokens.length
      current = tokens[index]
      nxt = tokens[index + 1]
      following = tokens[index + 2]
      if nxt && author_credit_volume_token_pair?(current, nxt, following)
        result << author_credit_token_with_text(SequenceMarker::NEUTRAL_MARKER, current)
        result << author_credit_token_with_text(normalize_author_credit_number(author_credit_token_raw(nxt)), nxt)
        index += 2
      elsif (number = author_credit_glued_volume_number(author_credit_token_raw(current)))
        result << author_credit_token_with_text(SequenceMarker::NEUTRAL_MARKER, current)
        result << author_credit_token_with_text(number, current)
        index += 1
      else
        result << author_credit_token_with_text(author_credit_token_compare(current), current)
        index += 1
      end
    end
    result
  end

  def author_credit_volume_token_pair?(word_token, number_token, following_token)
    word = author_credit_token_raw(word_token)
    number = author_credit_token_raw(number_token)
    return false unless author_credit_volume_number_token?(number)

    if word == "t"
      return false unless author_credit_roman_or_digit?(number)
      return false if author_credit_single_roman_letter?(number) && author_credit_initial_follower?(author_credit_token_raw(following_token))
    else
      return false unless AUTHOR_CREDIT_MARKER_WORDS.include?(word)
      return false if author_credit_single_roman_letter?(number) && author_credit_initial_continuation?(following_token)
    end

    true
  end

  def author_credit_volume_number_token?(token)
    author_credit_roman_or_digit?(token) || SequenceMarker::NUMBER_WORDS.key?(token)
  end

  def author_credit_roman_or_digit?(token)
    token.match?(/\A\d+\z/) || AUTHOR_CREDIT_ROMAN_VALUES.key?(token)
  end

  def author_credit_single_roman_letter?(token)
    token.length == 1 && AUTHOR_CREDIT_ROMAN_VALUES.key?(token)
  end

  def author_credit_initial_continuation?(following_token)
    following_token.is_a?(Array) && following_token[4] && following_token[3].match?(/\A[a-z]\z/)
  end

  def author_credit_initial_follower?(following)
    following.to_s.match?(/\A[a-z]\z/) ||
      (following.present? && following.match?(/\A[a-z]/) && !AUTHOR_CREDIT_FOLLOWER_WORDS.include?(following))
  end

  def author_credit_glued_volume_number(token)
    match = token.match(AUTHOR_CREDIT_GLUED_VOLUME)
    normalize_author_credit_number(match[1]) if match
  end

  def normalize_author_credit_number(value)
    token = value.to_s.downcase
    return token.to_i.to_s if token.match?(/\A\d+\z/)
    return SequenceMarker::NUMBER_WORDS.fetch(token) if SequenceMarker::NUMBER_WORDS.key?(token)

    AUTHOR_CREDIT_ROMAN_VALUES.fetch(token)
  end

  def author_credit_token_raw(token)
    token.is_a?(Array) ? token[3] : token
  end

  def author_credit_token_compare(token)
    token.is_a?(Array) ? token[0] : token
  end

  def author_credit_token_with_text(text, token)
    token.is_a?(Array) ? [ text, token[1], token[2] ] : text
  end

  def author_credit_byte_tokens(source)
    folded = +""
    starts = []
    ends = []
    byte_offset = 0

    source.grapheme_clusters.each do |cluster|
      source_start = byte_offset
      byte_offset += cluster.bytesize
      source_end = byte_offset
      next if author_credit_quote_cluster?(cluster)

      folded_cluster = TitleKey.fold(cluster)
      folded << folded_cluster
      folded_cluster.bytesize.times do
        starts << source_start
        ends << source_end
      end
    end

    canonical_cache = {}
    tokens = []
    folded.scan(TitleKey::WORD_PATTERN) do
      match = Regexp.last_match
      b_start, b_end = match.byteoffset(0)
      raw = match[0]
      norm = canonical_cache[raw] ||= TitleKey.new(raw).canonical
      tokens << [ norm, starts.fetch(b_start), ends.fetch(b_end - 1), raw, folded.getbyte(b_end) == 46 ]
    end
    tokens
  end

  def author_credit_quote_cluster?(cluster)
    cluster.each_char.all? { |char| TitleKey.quote_character?(char) || char == "\u200D" }
  end

  def initial_credit_byte_spans(source, author)
    parts = author.to_s.scan(/[[:alpha:]]+/)
    return [] if parts.size < 2

    surname = Regexp.escape(parts.last)
    initials = parts[0...-1].map { |part| Regexp.escape(part[0]) }
    letter = initials.first
    full_body = initials.map { |ch| "#{ch}\\.?" }.join("\\s*")
    extra = "[a-z](?![[:alnum:]])\\.?"
    sep = "(?:[._]+\\s*|\\s+)"
    patterns = [
      /(?<![[:alnum:]])#{full_body}\s*#{surname}(?![[:alnum:]])/i,
      /(?<![[:alnum:]])#{letter}\.?(?:#{sep}#{extra})+(?:#{sep})?#{surname}(?![[:alnum:]])/i
    ]
    patterns << /(?<![[:alnum:]])#{letter}(?:[._]+\s*|\s+)#{surname}(?![[:alnum:]])/i if initials.size > 1

    accepted = []
    patterns.each do |pattern|
      new_spans = []
      source.scan(pattern) do
        byte_start, byte_end = Regexp.last_match.byteoffset(0)
        next if ends_with_intra_word_apostrophe_before_byte?(source, byte_start)

        new_spans << (byte_start...byte_end)
      end
      next if new_spans.empty?

      if accepted.empty?
        accepted = new_spans
      else
        non_overlapping = reject_overlapping_sorted_spans(new_spans, accepted)
        accepted = merge_sorted_span_lists(accepted, non_overlapping) unless non_overlapping.empty?
      end
    end
    accepted
  end

  def ends_with_intra_word_apostrophe_before_byte?(source, byte_start)
    pos = byte_start
    saw_apostrophe = false
    while pos.positive?
      char_start = pos - 1
      char_start -= 1 while char_start.positive? && (source.getbyte(char_start) & 0xC0) == 0x80
      char = source.byteslice(char_start...pos)
      pos = char_start
      next if char == "\u200D"

      if AUTHOR_CREDIT_APOSTROPHE_CHARS.include?(char)
        saw_apostrophe = true
      else
        return saw_apostrophe && char.match?(AUTHOR_CREDIT_LETTER_OR_DIGIT)
      end
    end
    false
  end

  def match_sorted_phrase_byte_spans(tokens, wanted_phrases)
    return [] if tokens.empty? || wanted_phrases.empty?

    merged = []
    wanted_phrases.each do |wanted|
      next if wanted.length > tokens.length

      lps = kmp_prefix_table(wanted)
      matched = 0
      spans = []
      tokens.each_with_index do |token, index|
        word = token[0]
        matched = lps[matched - 1] while matched.positive? && word != wanted[matched]
        matched += 1 if word == wanted[matched]
        next unless matched == wanted.length

        start_index = index - wanted.length + 1
        spans << (tokens[start_index][1]...tokens[index][2])
        matched = lps[matched - 1]
      end
      next if spans.empty?

      merged = merged.empty? ? spans : merge_sorted_span_lists(merged, spans)
    end
    merged
  end

  def merge_sorted_span_lists(left, right)
    return right if left.empty?
    return left if right.empty?

    merged = []
    i = 0
    j = 0
    while i < left.length && j < right.length
      if left[i].begin <= right[j].begin
        merged << left[i]
        i += 1
      else
        merged << right[j]
        j += 1
      end
    end
    merged.concat(left[i..]) if i < left.length
    merged.concat(right[j..]) if j < right.length
    merged
  end

  def merge_already_sorted_spans(spans)
    spans.each_with_object([]) do |span, merged|
      if merged.last && spans_overlap?(merged.last, span)
        merged[-1] = merged.last.begin...[ merged.last.end, span.end ].max
      else
        merged << span
      end
    end
  end

  def reject_overlapping_sorted_spans(sorted_candidates, sorted_protected)
    return sorted_candidates if sorted_candidates.empty? || sorted_protected.empty?

    kept = []
    p_idx = 0
    p_len = sorted_protected.length
    sorted_candidates.each do |span|
      p_idx += 1 while p_idx < p_len && sorted_protected[p_idx].end <= span.begin
      kept << span unless p_idx < p_len && sorted_protected[p_idx].begin < span.end
    end
    kept
  end

  def mask_byte_spans_with_space(source, sorted_spans)
    out = +""
    cursor = 0
    sorted_spans.each do |span|
      out << source.byteslice(cursor...span.begin) << " "
      cursor = span.end
    end
    out << source.byteslice(cursor..)
    out
  end

  def spans_overlap?(left, right)
    left.begin < right.end && right.begin < left.end
  end

  def leftover_title_tokens(phrase_form, noise_tokens: ignorable_release_tokens)
    tokens = phrase_form.tokens
    covered = covered_token_positions(phrase_form, covered_metadata_phrases)
    tokens.each_with_index.filter_map do |token, index|
      next if covered[index]
      next if ignorable_release_token?(token, noise_tokens: noise_tokens) &&
        !non_comic_format_token?(tokens, covered, index) &&
        !numbered_partial_chapter_token?(tokens, covered, index)

      token
    end
  end

  def any_form_has_collection_phrase?(phrase_forms)
    phrase_forms.any? do |phrase_form|
      tokens = phrase_form.tokens
      next false if tokens.length < 2

      covered = covered_token_positions(phrase_form, covered_metadata_phrases)
      has_uncovered_collection_phrase?(tokens, covered)
    end
  end

  def has_uncovered_collection_phrase?(tokens, covered)
    seen_head = false
    tokens.each_with_index do |token, index|
      if covered[index]
        seen_head = false
        next
      end

      if seen_head && COLLECTION_TAIL_WORDS.include?(token)
        return true
      elsif COLLECTION_HEAD_WORDS.include?(token)
        seen_head = true
      elsif !ignorable_release_token?(token)
        seen_head = false
      end
    end
    false
  end

  def any_form_has_numbered_partial_chapter?(phrase_forms, metadata_phrases: covered_metadata_phrases, trailer: false)
    phrase_forms.any? do |phrase_form|
      tokens = phrase_form.tokens
      next false unless tokens.include?("chapters")

      covered = trailer ? trailer_covered_positions(phrase_form, metadata_phrases) : covered_token_positions(phrase_form, metadata_phrases)
      tokens.each_index.any? do |index|
        !covered[index] && numbered_partial_chapter_token?(tokens, covered, index)
      end
    end
  end

  def numbered_partial_chapter_token?(tokens, covered, index)
    return false unless tokens[index] == "chapters"

    next_token = tokens[index + 1]
    return false unless next_token.present? &&
      !covered[index + 1] &&
      next_token.match?(/\A\d+\z/) &&
      !next_token.match?(PUBLICATION_YEAR_TOKEN)

    follower = tokens[index + 2]
    return false if follower.present? && !covered[index + 2] && (
      NUMBERED_CHAPTER_NON_POSITION_FOLLOWERS.include?(follower) ||
        (BARE_AUDIO_BITRATES.include?(next_token) && active_audio_bitrate_context_words.include?(follower))
    )
    if follower.present? && !covered[index + 2] && follower.match?(/\A\d+\z/)
      next_follower = tokens[index + 3]
      return false if next_follower.present? && !covered[index + 3] && NUMBERED_CHAPTER_NON_POSITION_FOLLOWERS.include?(next_follower)
    end

    true
  end

  def non_comic_format_token?(tokens, covered, index)
    return false if @book.comicbook?
    return true if %w[comic comics manga].include?(tokens[index])
    return false unless tokens[index] == "graphic"

    !covered[index + 1] && %w[novel novels audio audiobook audiobooks].include?(tokens[index + 1])
  end

  def covered_token_positions(phrase_form, phrases)
    tokens = phrase_form.tokens
    boundaries = phrase_form.boundaries
    covered = Array.new(tokens.length, false)
    phrases.each do |phrase|
      next if phrase.empty? || phrase.length > tokens.length

      0.upto(tokens.length - phrase.length) do |index|
        next unless boundaries.include?(index) && boundaries.include?(index + phrase.length)
        next unless tokens[index, phrase.length] == phrase
        next if covered[index, phrase.length].any?

        covered.fill(true, index, phrase.length)
      end
    end
    covered
  end

  def ignorable_release_token?(token, noise_tokens: ignorable_release_tokens)
    return true if token.match?(/\A\d+(?:kbps)?\z/)
    return true if RELEASE_STOPWORDS.include?(token)

    noise_tokens.include?(token)
  end

  def legacy_ignorable_release_tokens
    @legacy_ignorable_release_tokens ||= (LEGACY_RELEASE_NOISE_WORDS + ReleaseParserService.language_tokens).to_set
  end

  def ignorable_release_tokens
    @ignorable_release_tokens ||= begin
      tokens = (RELEASE_NOISE_WORDS + ReleaseParserService.language_tokens).to_set
      unless @book.audiobook?
        AUDIO_ONLY_RELEASE_NOISE_WORDS.each { |word| tokens.delete(word) }
      end
      tokens
    end
  end

  def covered_metadata_phrases
    @covered_metadata_phrases ||= metadata_phrase_lists.sort_by { |phrase| -phrase.length }
  end

  def metadata_phrase_lists
    (title_phrase_lists + author_phrase_lists + series_phrase_lists + supplemental_metadata_phrase_lists).reject(&:empty?).uniq
  end

  def title_phrase_lists
    @title_phrase_lists ||= phrase_lists_for(@book.title)
  end

  def author_phrase_lists
    @author_phrase_lists ||= SearchTitleVariantService.call(@book.author).flat_map do |variant|
      forms = TitleKey.new(SequenceMarker.neutralize(variant)).forms.map(&:split)
      reversed = forms.filter_map do |tokens|
        [ tokens.last, *tokens[0...-1] ] if tokens.length >= 2
      end
      comma_flipped = if variant.include?(",")
        surname, given = variant.split(",", 2).map(&:strip)
        if surname.present? && given.present?
          TitleKey.new(SequenceMarker.neutralize("#{given} #{surname}")).forms.map(&:split)
        else
          []
        end
      else
        []
      end
      forms + reversed + comma_flipped
    end.reject(&:empty?).uniq
  end

  def series_phrase_lists
    SearchTitleVariantService.call(@book.series).flat_map do |variant|
      candidates = [ variant ]
      stripped = variant.sub(LEADING_SERIES_ARTICLE, "")
      candidates << stripped if stripped.present? && stripped != variant
      candidates.flat_map { |candidate| TitleKey.new(SequenceMarker.neutralize(candidate)).forms.map(&:split) }
    end
  end

  def supplemental_metadata_phrase_lists
    phrase_lists_for(@book.series_position) + whole_narrator_phrase_lists
  end

  def phrase_lists_for(text)
    SearchTitleVariantService.call(text).flat_map do |variant|
      TitleKey.new(SequenceMarker.neutralize(variant)).forms.map(&:split)
    end
  end

  def calculate_author_score
    return 50 if @comic_issue_match&.fetch(:status, nil) == :exact
    return 50 if @book.author.blank?  # Neutral if no author to match

    release_key = TitleKey.new(@search_result.title)
    author_key = TitleKey.new(@book.author)
    release_title = release_key.canonical
    author = author_key.canonical

    return 0 if release_title.blank? || author.blank?

    return 100 if release_key.substring_forms.any? do |title|
      author_key.substring_forms.any? { |name| title.include?(name) }
    end

    author_parts = author.split
    if author_parts.length > 1
      last_name = author_parts.last
      return 80 if release_title.include?(last_name) && last_name.length > 3
    end

    first_name = author_parts.first
    return 40 if release_title.include?(first_name) && first_name.length > 3

    0
  end

  # Language matching score (0-100)
  # 100 = matches requested, 50 = unknown/multi, 0 = wrong language
  def calculate_language_score
    requested_language = @request.language || SettingsService.get(:default_language)
    detected = @parsed[:languages]

    # Multi-language releases match any language
    return 100 if @parsed[:is_multi_language]

    # No language detected - treat as neutral (might match, might not)
    return 50 if detected.empty?

    return 100 if detected.include?(requested_language)

    0
  end

  def calculate_format_score
    detected = @parsed[:format]
    requested = @book.book_type&.to_sym

    return 50 if detected.nil?

    case requested
    when :audiobook
      detected == :audiobook ? 100 : 0
    when :ebook
      detected == :ebook ? 100 : 0
    when :comicbook
      detected == :comicbook ? 100 : 0
    else
      50
    end
  end

  # Health/availability score (0-100)
  # Based on seeders for torrents, always 100 for usenet
  def calculate_health_score
    # Usenet always has full availability
    return 100 if usenet?

    seeders = @search_result.seeders || 0

    # Normalize seeders to 0-100 scale
    # 0 seeders = 0, 1-5 = 20-60, 5-20 = 60-80, 20+ = 80-100
    case seeders
    when 0
      0
    when 1..5
      20 + (seeders * 8)
    when 6..20
      60 + ((seeders - 5) * 1.3).round
    else
      [ 80 + ((seeders - 20) * 0.2).round, 100 ].min
    end
  end

  def usenet?
    # Usenet results typically have download_url but no magnet and no seeders
    @search_result.download_url.present? &&
      @search_result.magnet_url.blank? &&
      @search_result.seeders.nil?
  end

  def file_size_limit
    self.class.file_size_assessment(@search_result.size_bytes, @book.book_type)
  end

  def bounded_release_total(value, issue_status)
    total = value.clamp(0, 100)
    total = [ total, COMIC_ISSUE_UNKNOWN_MAX_SCORE ].min if issue_status == :unknown
    total = 0 if issue_status == :mismatch
    total
  end

  def comic_issue_adjustment
    @comic_issue_match&.fetch(:status, nil) == :exact ? COMIC_ISSUE_EXACT_BONUS : 0
  end

  def classify_comic_issue_match
    requested = @book.issue_number_for_matching
    return unless requested

    detected = detect_comic_issue_number
    return { status: :unknown, requested: requested, detected: nil } unless detected
    return { status: :unknown, requested: requested, detected: detected[:value] } if detected[:ambiguous]

    normalized_requested = normalize_issue_number(requested)
    normalized_detected = normalize_issue_number(detected[:value])
    status = if normalized_requested == normalized_detected
      comic_issue_run_year_conflict?(detected) ? :unknown : :exact
    elsif numeric_issue_number?(normalized_requested) && numeric_issue_number?(normalized_detected)
      :mismatch
    else
      :unknown
    end

    { status: status, requested: requested, detected: detected[:value] }
  end

  def detect_comic_issue_number
    title = @search_result.title.to_s
    series_tokens = @book.series.to_s.downcase.scan(/[[:alnum:]]+/)
    return if series_tokens.empty?

    separator = '[\s._:–—-]'
    series_separator = "[\\s._:,&/'’()!?+\\[\\]–—-]"
    run_year = '(?:19|20)\d{2}'
    year_metadata = "(?:[\\(\\[]#{run_year}[\\)\\]]|#{run_year})"
    series_pattern = series_tokens.map { |token| Regexp.escape(token) }.join("#{series_separator}*")
    series_match = title.match(
      /\A#{separator}*(?:#{year_metadata}#{separator}+)*?(?<series>#{series_pattern})(?![[:alnum:]])/i
    )
    return unless series_match

    series_range = series_match.begin(:series)...series_match.end(:series)
    tail_offset = series_match.end(:series)
    tail = title[tail_offset..]
    marker = '(?:#|(?<![[:alnum:]])(?:issues?|no\.?|numbers?)(?![[:alnum:]])\s*#?\s*)'
    issue_value = COMIC_ISSUE_VALUE_PATTERN
    issue = "(?<issue>#{issue_value})"
    issue_terminator = '(?=\z|\s|[._:\(\[])'
    tail, consumed = extract_leading_comic_run_year(tail, separator:, marker:, issue_value:)
    tail_offset += consumed

    explicit = tail.match(/\A#{separator}*#{marker}\s*#{issue}#{issue_terminator}/i)
    if explicit
      return comic_issue_detection(
        explicit,
        tail,
        title: title,
        series_range: series_range,
        tail_offset: tail_offset,
        marker: marker,
        issue_value: issue_value
      )
    end

    plain = tail.match(/\A\s+#{issue}#{issue_terminator}/i)
    return unless plain
    return if plain[:issue].match?(/\A(?:19|20)\d{2}\z/)

    comic_issue_detection(
      plain,
      tail,
      title: title,
      series_range: series_range,
      tail_offset: tail_offset,
      marker: marker,
      issue_value: issue_value
    )
  end

  def extract_leading_comic_run_year(tail, separator:, marker:, issue_value:)
    wrapped = tail.match(/\A#{separator}*[\(\[](?<year>(?:19|20)\d{2})[\)\]]/)
    return [ tail[wrapped.end(0)..], wrapped.end(0) ] if wrapped

    plain = tail.match(
      /\A#{separator}*(?<year>(?:19|20)\d{2})(?=#{separator}+(?:#{marker})?#{issue_value}(?![[:alnum:]]))/i
    )
    return [ tail[plain.end(0)..], plain.end(0) ] if plain

    [ tail, 0 ]
  end

  def comic_issue_detection(match, tail, title:, series_range:, tail_offset:, marker:, issue_value:)
    issue_range = (tail_offset + match.begin(:issue))...(tail_offset + match.end(:issue))
    run_years = comic_run_years(title, excluded_ranges: [ series_range, issue_range ])
    remainder = tail[match.end(0)..]
    ambiguous = run_years.many? || additional_comic_issue?(remainder, marker:, issue_value:, run_years:)

    { value: match[:issue], ambiguous: ambiguous, run_year: run_years.one? ? run_years.first : nil }
  end

  def comic_run_years(title, excluded_ranges:)
    title.to_enum(
      :scan,
      /(?<![[:alnum:]])(?<year>(?:19|20)\d{2})(?![[:alnum:]])/
    ).filter_map do
      match = Regexp.last_match
      range = match.begin(:year)...match.end(:year)
      next if excluded_ranges.any? { |excluded| ranges_overlap?(range, excluded) }

      match[:year].to_i
    end.uniq
  end

  def ranges_overlap?(left, right)
    left.begin < right.end && right.begin < left.end
  end

  def additional_comic_issue?(tail, marker:, issue_value:, run_years:)
    return true if tail.match?(/#{marker}\s*#{issue_value}(?![[:alnum:]])/i)

    tail.to_enum(
      :scan,
      /(?<![[:alnum:]])(?<additional>#{issue_value})(?![[:alnum:]])/i
    ).any? do
      additional_comic_issue_value?(Regexp.last_match[:additional], run_years)
    end
  end

  def additional_comic_issue_value?(value, run_years)
    !value.match?(/\A(?:19|20)\d{2}\z/) || !run_years.include?(value.to_i)
  end

  def comic_issue_run_year_conflict?(detected)
    return false if detected[:run_year].blank?

    requested_year = @book.series_start_year
    return @book.comic_vine_id.to_s.start_with?("4000-") if requested_year.blank?

    detected[:run_year] != requested_year
  end

  def explicit_format_conflict?
    detected = @parsed[:format]
    requested = @book.book_type&.to_sym
    detected.present? && requested.in?([ :audiobook, :ebook, :comicbook ]) && detected != requested
  end

  def normalize_issue_number(value)
    normalized = value.to_s.delete_prefix("#").squish.downcase
    numeric_stem = normalized.match(/\A0*(\d+)((?:\.\d+)?(?:[a-z]|-[a-z])?)\z/i)
    return normalized unless numeric_stem

    "#{numeric_stem[1].to_i}#{numeric_stem[2]}"
  end

  def numeric_issue_number?(value)
    value.to_s.match?(/\A\d+\z/)
  end

  def trigram_similarity(str1, str2)
    return 100 if str1 == str2
    return 0 if str1.blank? || str2.blank?

    trigrams1 = to_trigrams(str1)
    trigrams2 = to_trigrams(str2)

    return 0 if trigrams1.empty? || trigrams2.empty?

    intersection = (trigrams1 & trigrams2).size
    union = (trigrams1 | trigrams2).size

    ((intersection.to_f / union) * 100).round
  end

  def to_trigrams(str)
    padded = "  #{str}  "
    (0..padded.length - 3).map { |i| padded[i, 3] }.to_set
  end
end

// Category configuration. The engine is generic; a category only supplies prompts, which spec keys exist, which of them
// decide compatibility, and (for lowering links) the rule that keeps ride-height links apart from headlight links.

export interface SpecKey { key: string; unit: string | null; numeric: boolean; tolerance?: number }
export interface CategoryConfig {
  slug: string; label: string;
  specKeys: SpecKey[];
  criticalKeys: string[];          // a mismatch on any of these means "not compatible"
  requiredKeys: string[];          // all of these must be known and equal on both sides for a direct interchange
  functionField?: { field: string; allowed: string[]; description: string };   // findings outside `allowed` are rejected, never merged
  oemPrompt: (v: VehicleQuery, numbers: string[]) => string;
  competitorPrompt: (v: VehicleQuery) => string;
}
export interface VehicleQuery { make: string; model: string; chassis_code?: string | null; year_from?: number | null; year_to?: number | null; suspension_system?: string | null; region?: string | null }

const vehicleText = (v: VehicleQuery) =>
  `${v.make} ${v.model}${v.chassis_code ? ' (' + v.chassis_code + ')' : ''}${v.year_from ? ' ' + v.year_from : ''}${v.year_to && v.year_to !== v.year_from ? '-' + v.year_to : ''}${v.region ? ' ' + v.region + ' market' : ''}`;

const JSON_RULES = `Return your final answer as ONE json code block: {"findings":[...]}. Rules: every finding needs "source_url" (a page you actually found with the search tool) and "quote" (exact words copied from that page that contain the number or part number you report). If you cannot find something, return fewer findings or an empty array. NEVER estimate, infer or fill gaps. Do not report a value that is not in the quote.`;

// Competitor listings are quoted field by field, so the single-quote rule above does not apply to them.
const COMPETITOR_JSON_RULES = `Return your final answer as ONE json code block: {"findings":[...]}. Every finding needs "source_url" (a page you actually found with the search tool) and these quotations, each ONE unbroken passage copied exactly from that page, never joined and never using "...": "identity_quote" (required: the product title or name line only; it does not have to contain the part number), "fitment_quote" (the page's own words naming the vehicle, chassis and years; omit if none), "price_quote" (only the shortest passage holding the current price and its currency words, e.g. "$99.00 USD"; do not include an old or "save" price; omit if none). "part_number" is the seller's own SKU exactly as printed, suffix included; omit it if the page does not print one. Never take anything from the URL. Report currency only if the page states it. If you cannot find something, omit it. NEVER estimate, infer or fill gaps.`;

const COMPONENT_RULES = `Classify every finding with "component" - REQUIRED, exactly one of: "link_rod" (only the rod / link / linkage that connects the suspension to the body height sensor, sold as its own part or kit), "sensor_with_link" (a height sensor assembly that includes a coupling rod or linkage - this is NOT a lowering link just because it has a rod), "sensor_only" (the sensor without any link), "unknown" (the page does not make clear which it is). When unsure use "unknown". Headlight / xenon / lighting leveling sensors are never relevant: report them with link_function "headlight_leveling" or leave them out.`;

export const LOWERING_LINKS: CategoryConfig = {
  slug: 'air-suspension-lowering-links',
  label: 'Air suspension lowering links (ride-height sensor links)',
  specKeys: [
    { key: 'length_mm', unit: 'mm', numeric: true, tolerance: 0.5 },
    { key: 'thread', unit: null, numeric: false },
    { key: 'end_fitting', unit: null, numeric: false },
    { key: 'rod_diameter_mm', unit: 'mm', numeric: true, tolerance: 0.2 },
    { key: 'hole_dia_mm', unit: 'mm', numeric: true, tolerance: 0.2 },
    { key: 'ball_stud_dia_mm', unit: 'mm', numeric: true, tolerance: 0.2 },
    { key: 'sensor_type', unit: null, numeric: false },
  ],
  criticalKeys: ['length_mm', 'thread', 'end_fitting', 'rod_diameter_mm', 'hole_dia_mm', 'ball_stud_dia_mm', 'sensor_type'],
  requiredKeys: ['length_mm', 'end_fitting'],
  functionField: { field: 'link_function', allowed: ['ride_height_sensor'], description: 'ride-height sensor link between the axle/control arm and the body height sensor' },
  oemPrompt: (v, numbers) => `Find the OEM ride-height SENSOR links (the rod between the suspension and the body-height sensor of the air suspension) for: ${vehicleText(v)}. ` +
    (numbers.length ? `Also look up these known part numbers: ${numbers.join(', ')}. ` : '') +
    `Prefer official Audi / Volkswagen Group sources (audi.com, parts.audiusa.com, volkswagen.com) and manufacturer pages over retailers and marketplaces; a retailer is never manufacturer verification. Report for each: part_number, manufacturer, part_kind ("oem" or "aftermarket"), position (exactly one of "front","rear","front_left","front_right","rear_left","rear_right","all","unspecified"), link_function (must be "ride_height_sensor"; use "headlight_leveling" for headlight-aim sensor links so they can be excluded), component, specs {length_mm, thread, end_fitting, rod_diameter_mm, hole_dia_mm, ball_stud_dia_mm, sensor_type} (only those stated in the quote), superseded_by (only if the page says so), source_kind ("retailer"|"forum"|"spec_database"|"other"), source_url, quote. ${COMPONENT_RULES} ${JSON_RULES}`,
  competitorPrompt: (v) => `Find aftermarket adjustable or lowering ride-height sensor links (air suspension) sold by other companies for: ${vehicleText(v)}. Prefer the maker's own product page (brand website) with technical specifications over marketplace listings (eBay, Amazon). Ignore headlight-leveling links. Only genuine aftermarket lowering links count (component "link_rod"); replacement sensors and sensor assemblies are not competitors. Do NOT report anything from TGK Motorsport, Nemesis Autosport, tgkmotorsport.com or nemesisautosport.com: they are our own products and storefronts. Report: name, manufacturer, part_number, price (number, only if shown), currency, fits_vehicle (true only if the page lists this vehicle), claimed_fitment (page's own words), adjustability, materials, dimensions {length_mm, ...} (only if stated), component, source_url. ${COMPONENT_RULES} ${COMPETITOR_JSON_RULES}`,
};

export const GENERIC: CategoryConfig = {
  slug: 'generic', label: 'Generic parts research',
  specKeys: [{ key: 'length_mm', unit: 'mm', numeric: true, tolerance: 0.5 }, { key: 'thread', unit: null, numeric: false }],
  criticalKeys: ['length_mm', 'thread'], requiredKeys: ['length_mm'],
  oemPrompt: (v, numbers) => `Find OEM and aftermarket part numbers and dimensions for the part type the user names, for: ${vehicleText(v)}. ${numbers.length ? 'Known numbers: ' + numbers.join(', ') + '. ' : ''}Report part_number, manufacturer, part_kind, position, specs (only stated in the quote), source_kind, source_url, quote. ${COMPONENT_RULES} ${JSON_RULES}`,
  competitorPrompt: (v) => `Find competitor products for: ${vehicleText(v)}. Report name, manufacturer, part_number, price (only if shown), currency, fits_vehicle, dimensions, source_url. ${COMPETITOR_JSON_RULES}`,
};

export function categoryFor(slug: string | null | undefined): CategoryConfig { return slug === LOWERING_LINKS.slug ? LOWERING_LINKS : GENERIC; }
export const SYSTEM_PROMPT = 'You are a careful automotive parts researcher for a performance-parts company. You use the web search tool and report only what the sources say. You never guess part numbers, dimensions, prices or fitment. When sources disagree or you cannot find something, you say so by omitting it.';

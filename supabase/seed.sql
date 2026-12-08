-- =====================================================================
-- Newscasa: starting outlets and feeds (UK, v1)
-- Safe to re-run: existing outlets and feeds are skipped.
-- Outlet ratings are left empty on purpose; they're set after
-- calibration, from real article scores.
-- =====================================================================

insert into public.outlets (name, homepage_url, country, language) values
  ('BBC News',        'https://www.bbc.co.uk/news',     'GB', 'en'),
  ('Sky News',        'https://news.sky.com',           'GB', 'en'),
  ('The Independent', 'https://www.independent.co.uk',  'GB', 'en'),
  ('The Telegraph',   'https://www.telegraph.co.uk',    'GB', 'en'),
  ('Daily Mail',      'https://www.dailymail.co.uk',    'GB', 'en'),
  ('Daily Express',   'https://www.express.co.uk',      'GB', 'en'),
  ('The Guardian',    'https://www.theguardian.com',    'GB', 'en')
on conflict (name) do nothing;

insert into public.feeds (outlet_id, url, section, kind)
select o.id, f.url, f.section, 'rss'
from (values
  ('BBC News',        'https://feeds.bbci.co.uk/news/rss.xml',              'Top stories'),
  ('BBC News',        'https://feeds.bbci.co.uk/news/uk/rss.xml',           'UK'),
  ('BBC News',        'https://feeds.bbci.co.uk/news/politics/rss.xml',     'Politics'),
  ('BBC News',        'https://feeds.bbci.co.uk/news/business/rss.xml',     'Business'),
  ('Sky News',        'https://feeds.skynews.com/feeds/rss/home.xml',       'Top stories'),
  ('Sky News',        'https://feeds.skynews.com/feeds/rss/uk.xml',         'UK'),
  ('Sky News',        'https://feeds.skynews.com/feeds/rss/politics.xml',   'Politics'),
  ('The Independent', 'https://www.independent.co.uk/news/uk/rss',          'UK'),
  ('The Independent', 'https://www.independent.co.uk/news/uk/politics/rss', 'Politics'),
  ('The Telegraph',   'https://www.telegraph.co.uk/rss.xml',                'Top stories'),
  ('The Telegraph',   'https://www.telegraph.co.uk/news/rss.xml',           'News'),
  ('The Telegraph',   'https://www.telegraph.co.uk/business/rss.xml',       'Business'),
  ('Daily Mail',      'https://www.dailymail.co.uk/home/index.rss',         'Top stories'),
  ('Daily Mail',      'https://www.dailymail.co.uk/news/index.rss',         'News'),
  ('Daily Express',   'https://www.express.co.uk/posts/rss/1/uk',           'UK'),
  ('The Guardian',    'https://www.theguardian.com/uk-news/rss',            'UK'),
  ('The Guardian',    'https://www.theguardian.com/politics/rss',           'Politics'),
  ('The Guardian',    'https://www.theguardian.com/business/rss',           'Business')
) as f(outlet, url, section)
join public.outlets o on o.name = f.outlet
on conflict (url) do nothing;